#include "../Docs/Codex/SharedABI/LumenRawABI.h"
#include "BayerPipeline.h"
using FRead = texture2d<float, access::read>;
using FWrite = texture2d<float, access::write>;
using FRW = texture2d<float, access::read_write>;
using URead = texture2d<uint, access::read>;

inline uint2 clampU2(int2 p, uint2 size) {
    return uint2(clamp(p, int2(0), int2(size)-1));
}
inline float4 readBilinearRGBA32F(FRead t, float2 xy) {
    uint2 dim(t.get_width(), t.get_height());
    int2 p = int2(floor(xy));
    float2 f = fract(xy);
    return mix(mix(t.read(clampU2(p, dim)), t.read(clampU2(p+int2(1,0),dim)), f.x),
               mix(t.read(clampU2(p+int2(0,1),dim)), t.read(clampU2(p+1,dim)), f.x), f.y);
}
inline float readBilinearR32F(FRead t, float2 xy) { return readBilinearRGBA32F(t,xy).r; }
inline float2 neumaierAdd(float2 acc, float x) {
    float s = acc.x, t = s+x;
    float c = acc.y + (fabs(s) >= fabs(x) ? ((s-t)+x) : ((x-t)+s));
    return float2(t,c);
}
constant float3 p3Y = float3(0.2289746f,0.6917385f,0.0792869f);
inline float peak(float3 c) { return max(c.x,max(c.y,c.z)); }
inline float minimumColor(float3 c) { return min(c.x,min(c.y,c.z)); }

kernel void linearize_raw_bayer(URead rawIn [[texture(0)]], FWrite linOut [[texture(1)]],
    constant LRLinearizeParams& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float4 black(p.blackLevel0,p.blackLevel1,p.blackLevel2,p.blackLevel3);
    float b = black[(gid.x&1u) + 2*(gid.y&1u)];
    float code = float((rawIn.read(gid).x >> p.rawShift) & p.rawMask) * p.dngScaleFactor;
    float span = 1.0f/p.invWhiteSpan + p.blackLevel0 - b;
    linOut.write(float4((code-b)*p.exposureScale/span),gid);
}

inline float3 unpack(FRead t, int2 q, uint ten) {
    float3 normalized = t.read(clampU2(q,uint2(t.get_width(),t.get_height()))).rgb;
    // Recover the exact packed word before extracting high bits. P010's
    // maximum code is 65472, so multiplying a normalized sample by 1023 is wrong.
    uint3 value = uint3(round(normalized * (ten ? 65535.0f : 255.0f)));
    return float3(ten ? ((value >> 6u) & 1023u) : value);
}
inline float3 codeAt(FRead t, float2 xy, uint ten) {
    int2 p = int2(floor(xy));
    float2 f = fract(xy);
    return mix(mix(unpack(t,p,ten),unpack(t,p+int2(1,0),ten),f.x),
               mix(unpack(t,p+int2(0,1),ten),unpack(t,p+1,ten),f.x),f.y);
}
inline float3 videoP3(float y, float2 c, constant LRLinearizeParams& p) {
    if (p.is10Bit) {
        y = p.isFullRange ? y/1023.0f : (y-64.0f)/876.0f;
        c = (c-512.0f)/(p.isFullRange ? 1023.0f : 896.0f);
    } else {
        y = p.isFullRange ? y/255.0f : (y-16.0f)/219.0f;
        c = (c-128.0f)/(p.isFullRange ? 255.0f : 224.0f);
    }
    float3 rgb = y + (p.ycbcrMatrixID == 2 ?
        float3(1.4746f*c.y, -0.164553f*c.x-0.571353f*c.y, 1.8814f*c.x) :
        (p.ycbcrMatrixID == 0 ? float3(1.402f*c.y,-0.344136f*c.x-0.714136f*c.y,1.772f*c.x) :
        float3(1.5748f*c.y,-0.187324f*c.x-0.468124f*c.y,1.8556f*c.x)));
    if (p.transferID == 3) {
        rgb = select((exp((rgb-0.55991073f)/0.17883277f)+0.28466892f)/12.0f,
                     rgb*abs(rgb)/3.0f,rgb<=0.5f)*p.hlgWhiteScale;
    } else if (p.transferID == 2) {
        rgb = select(pow(max((rgb+0.09929683f)/1.09929683f,0.0f),float3(1.0f/0.45f)),rgb/4.5f,rgb<0.08124285f);
    } else if (p.transferID == 1) {
        rgb = select(pow(max((rgb+0.055f)/1.055f,0.0f),float3(2.4f)),rgb/12.92f,rgb<=0.04045f);
    }
    if (p.gamutID == 1) {
        rgb = float3x3(float3(1.343578f,-0.065298f,0.002822f),
                       float3(-0.282180f,1.075788f,-0.019598f),
                       float3(-0.061398f,-0.010490f,1.016776f))*rgb;
    } else if (p.gamutID == 2) {
        rgb = float3x3(float3(0.822462f,0.033194f,0.017083f),
                       float3(0.177538f,0.966806f,0.072397f),
                       float3(0,0,0.910520f))*rgb;
    }
    if (p.exposureScale==1.0f) return rgb;
    return rgb*p.exposureScale;
}
// All warps are inverse gathers in unrotated sensor coordinates. The solver
// composes its correction in [-1,1] before applying the per-row gyro seed.
struct WarpState { float3x3 correction; float error; uint drop; float prePx; float postPx; float3x3 best; };
static_assert(sizeof(WarpState)==112, "WarpState stride");
static_assert(__builtin_offsetof(WarpState, drop)==52, "WarpState drop");
static_assert(__builtin_offsetof(WarpState, prePx)==56, "WarpState pre");
static_assert(__builtin_offsetof(WarpState, postPx)==60, "WarpState post");
static_assert(__builtin_offsetof(WarpState, best)==64, "WarpState best");
inline float2 project(float3 v) { return v.xy/v.z; }
inline float2 warpCentered(float2 centered, device const float* rows, device const WarpState& warp, float2 dim) {
    float2 q = (project(warp.correction*float3(centered,1))+1)*0.5f*dim-0.5f;
    if (!all(isfinite(q))) return float2(-1.0f);
    device const float* a = rows + 9*int(clamp(q.y,0.0f,dim.y-1));
    float3 v(q,1);
    return project(float3(dot(float3(a[0],a[1],a[2]),v),dot(float3(a[3],a[4],a[5]),v),
                          dot(float3(a[6],a[7],a[8]),v)));
}
inline float2 warpPoint(float2 uv, device const float* rows, device const WarpState& warp, float2 dim) {
    return warpCentered(uv*2-1,rows,warp,dim);
}
// All observations in a video batch have the same full-gate dimensions.
// Reuse only the normalized site. Every homography and row seed stays distinct.
inline float2 batchCenter(uint2 g, FRead y, uint mask) {
    if (mask==0u) return float2(0.0f);
    float2 dim=float2(float(y.get_width()),float(y.get_height()));
    return ((float2(g)+0.5f)/dim)*2-1;
}
// The camera's 420f planes are UNORM, never FP32 filtered textures.
// Read four normalized texels before scaling. P010 must unpack first.
inline float3 videoCode(FRead plane, float2 q, uint ten) {
    if (ten!=0u) return codeAt(plane,q,ten);
    // Both 420f planes use at most two components. Clamp the footprint
    // once, including negative chroma offsets and the final half texel.
    uint2 last=uint2(plane.get_width(),plane.get_height())-1u;
    float2 pos=clamp(q,float2(0.0f),float2(last));
    uint2 lo=uint2(pos), hi=min(lo+1u,last);
    float2 f=pos-float2(lo);
    float2 top=mix(plane.read(lo).xy,plane.read(uint2(hi.x,lo.y)).xy,f.x);
    float2 bottom=mix(plane.read(uint2(lo.x,hi.y)).xy,plane.read(hi).xy,f.x);
    return float3(mix(top,bottom,f.y)*255.0f,0.0f);
}
inline float4 videoPixel(FRead y, FRead uv, uint2 g, constant LRLinearizeParams& p,
                         device const float* rows, device const WarpState& warp, bool aligned) {
    float2 q=float2(g);
    if (aligned) {
        if (warp.drop) return float4(0);
        float2 dim=float2(float(y.get_width()),float(y.get_height()));
        q=warpPoint((q+0.5f)/dim,rows,warp,dim);
        if (!all(isfinite(q)) || any(q<0) || any(q>dim-1)) return float4(0);
    }
    // Interior 420f gathers have already passed the warp bounds check.
    // Luma is scalar. Avoid a second clamp and unused chroma lanes.
    if (!p.is10Bit && p.isFullRange) {
        uint2 lo=uint2(q);
        float l=y.read(lo).r;
        if (aligned) {
            uint2 hi=min(lo+1u,uint2(y.get_width(),y.get_height())-1u);
            float2 f=q-float2(lo);
            l=mix(mix(l,y.read(uint2(hi.x,lo.y)).r,f.x),
                  mix(y.read(uint2(lo.x,hi.y)).r,y.read(hi).r,f.x),f.y);
        }
        float2 c=videoCode(uv,q*0.5f+float2(p.chromaOffsetX,-0.25f),0u).xy;
        return float4(videoP3(l*255.0f,c,p),1.0f);
    }
    float l=aligned ? videoCode(y,q,p.is10Bit).x :
        (p.is10Bit ? unpack(y,int2(g),1u).x : y.read(g).r*255.0f);
    float2 c=videoCode(uv,q*0.5f+float2(p.chromaOffsetX,-0.25f),p.is10Bit).xy;
    return float4(videoP3(l,c,p),1.0f);
}

// A full SIMD group owns an 8x4 output block. Exchange the exact UNORM
// reads in registers, preserving the scalar gather's clamp and mix order.
// Integer origins are independent for each observation and each plane.
inline float2 sharedUV(FRead uv, uint lane, uint2 origin, uint2 last, uint2 rel, float2 f) {
    uint2 at=min(origin+uint2(lane%6u,lane/6u),last);
    float2 v=uv.read(at).xy;
    uint i=6u*rel.y+rel.x;
    float2 a=mix(simd_shuffle(v,ushort(i)),simd_shuffle(v,ushort(i+1u)),f.x);
    float2 b=mix(simd_shuffle(v,ushort(i+6u)),simd_shuffle(v,ushort(i+7u)),f.x);
    return mix(a,b,f.y)*255.0f;
}
inline float sharedY(FRead y, uint lane, uint2 origin, uint2 last, uint2 rel, float2 f) {
    uint2 at=origin+uint2(2u*(lane%5u),lane/5u);
    float2 v=float2(y.read(min(at,last)).r,y.read(min(at+uint2(1,0),last)).r);
    uint i=5u*rel.y+rel.x/2u;
    float2 a=simd_shuffle(v,ushort(i)), b=simd_shuffle(v,ushort(i+1u));
    float2 c=simd_shuffle(v,ushort(i+5u)), d=simd_shuffle(v,ushort(i+6u));
    float2 top=(rel.x&1u)!=0u ? float2(a.y,b.x) : a;
    float2 bottom=(rel.x&1u)!=0u ? float2(c.y,d.x) : c;
    return mix(mix(top.x,top.y,f.x),mix(bottom.x,bottom.y,f.x),f.y);
}
inline float4 batchPixel(FRead y, FRead uv, uint2 g, constant LRLinearizeParams& p,
                         device const float* rows, device const WarpState& warp, bool aligned, uint lane, float2 centered) {
    // Keep P010, partial validity and wide projective footprints scalar.
    // Never call a shuffle in a divergent branch or from opticalSkirt.
    if (p.is10Bit || !p.isFullRange) return videoPixel(y,uv,g,p,rows,warp,aligned);
    uint2 last=uint2(y.get_width(),y.get_height())-1u;
    float2 q=float2(g);
    if (aligned) {
        if (warp.drop) return float4(0);
        float2 dim=float2(last+1u);
        q=warpCentered(centered,rows,warp,dim);
        bool valid=all(isfinite(q)) && all(q>=0) && all(q<=float2(last));
        if (!simd_all(valid)) return videoPixel(y,uv,g,p,rows,warp,aligned);
    }
    uint2 endUV=uint2(uv.get_width(),uv.get_height())-1u;
    float2 pos=clamp(q*0.5f+float2(p.chromaOffsetX,-0.25f),float2(0),float2(endUV));
    uint2 lo=uint2(pos), base=uint2(simd_min(lo.x),simd_min(lo.y));
    uint2 offset=lo-base;
    uint2 start=uint2(q), origin=start;
    if (aligned) origin=uint2(simd_min(start.x),simd_min(start.y));
    uint2 rel=start-origin;
    if (!simd_all(all(offset<=uint2(4,3)) && all(rel<=uint2(8,4))))
        return videoPixel(y,uv,g,p,rows,warp,aligned);
    float l=aligned ? sharedY(y,lane,origin,last,rel,q-float2(start)) : y.read(g).r;
    float2 c=sharedUV(uv,lane,base,endUV,offset,pos-float2(lo));
    return float4(videoP3(l*255.0f,c,p),1.0f);
}

// Only a partially saturated, admitted streak needs the optical skirt.
// Sample it through the same warp and transfer function as the center.
inline float3 opticalSkirt(FRead yPlane, FRead uv, uint2 g, constant LRLinearizeParams* p,
                         device const float* rows, device const WarpState* warp, bool aligned,
                         float3 value, float guardLevel) {
    float luminance=dot(value,p3Y);
    if (!(luminance>0.0f) || peak(value)<guardLevel || minimumColor(value)>=guardLevel) return value;
    float3 total(0.0f);
    float w=0.0f;
    constexpr int2 offsets[4]={int2(-2,0),int2(2,0),int2(0,-2),int2(0,2)};
    for (uint i=0u; i<4u; ++i) {
        uint2 at=clampU2(int2(g)+offsets[i],uint2(yPlane.get_width(),yPlane.get_height()));
        float4 q=p!=nullptr ? videoPixel(yPlane,uv,at,*p,rows,*warp,aligned) : yPlane.read(at);
        float y=dot(q.rgb,p3Y);
        if (q.a==0 || peak(q.rgb)>=guardLevel || y<=0.0001f) continue;
        float k=(peak(q.rgb)-minimumColor(q.rgb)+0.02f)*y;
        total+=(peak(q.rgb)-minimumColor(q.rgb)+0.02f)*q.rgb;
        w+=k;
    }
    // The gate already implies smoothstep(...,guardLevel,peak)==1.
    if (!(w>0.0f)) return value;
    return total*(luminance/w);
}

inline void trailObservation(float4 input, FRead y, FRead uv, uint2 gid,
    constant LRLinearizeParams* color, device const float* table, device const WarpState* warp,
    bool aligned, constant LRLightTrailParams& p, FRW trailSum, FRW trailMeta,
    thread float3& bg, thread float2& stats, thread float4& t, thread float2& meta,
    thread bool& loaded, thread bool& changed, thread float& tau) {
    uint2 evenSite=uint2(2u*gid.x,gid.y), oddSite=evenSite+uint2(1,0);
    float sigma=sqrt(max(stats.y/max(stats.x-1,1.0f),p.sigmaFloor*p.sigmaFloor));
    tau=max(p.tauTrailAbs,p.kTrail*sigma);
    float dy=dot(input.rgb-bg,p3Y);
    float cap=max(1.0f,float(p.nBgCap));
    bool seeded=stats.x>0.0f;
    float decay=color!=nullptr && color->cometDecay>0.0f ? color->cometDecay : p.decayGamma;
    // A first-frame light is indistinguishable from a lamp until it
    // leaves. Promote the old level on a downward transition and restart
    // the background at the newly exposed value. Never mix the two modes.
    bool falling=input.a>0 && seeded && dy < -tau;
    bool hit=input.a>0 && seeded && (dy>tau || falling);
    float3 candidate=falling ? bg : input.rgb;
    if (!loaded && (hit || decay<1.0f)) {
        t=trailSum.read(gid);
        meta=float2(trailMeta.read(evenSite).r,trailMeta.read(oddSite).r);
        loaded=true;
    }
    if (decay<1.0f && t.a>0) {
        changed=true;
        // Actual LSE mass is Z*exp(m). Decay the anchor only, keeping
        // normalized weights well scaled even after a long gap.
        meta.y*=decay;
        meta.x+=log(decay);
        if (t.a<1e-6f || meta.y<0.25f*tau) { t=float4(0); meta=float2(0); }
    }
    if (input.a>0 && (!seeded || falling)) {
        bg=input.rgb;
        stats=float2(1.0f,0.0f);
        tau=p.tauTrailAbs;
    } else if (input.a>0 && !hit && dy<=max(p.tauBgAbs,p.kBg*sigma) && abs(dy)<=p.kDark*sigma) {
        if (stats.x>=cap) stats.y*=max(stats.x-2.0f,0.0f)/max(stats.x-1.0f,1.0f);
        stats.x=min(stats.x+1.0f,cap);
        bg+=(input.rgb-bg)/stats.x;
        stats.y+=dy*dot(input.rgb-bg,p3Y);
    }
    if (hit) {
        changed=true;
        // On the reverse transition the old pixels are no longer in
        // the input planes. Never borrow hue from the newly visible scene.
        float3 hue=falling || peak(bg)>=p.cGuard ? candidate :
            opticalSkirt(y,uv,gid,color,table,warp,aligned,candidate,p.cGuard);
        float4 streak(hue,1.0f);
        // Permanent uses the absolute peak and keeps its admission
        // decision. Later background/variance updates cannot erase it.
        float strength=decay<1.0f ? abs(dy) : dot(candidate,p3Y);
        float z=p.beta*strength;
        if (t.a==0) { t=streak; meta.x=z; }
        else if (z>meta.x) { t=t*exp(meta.x-z)+streak; meta.x=z; }
        else t+=exp(z-meta.x)*streak;
        meta.y=max(meta.y,strength);
    }
}

// Up to six consecutive observations share one read/write of full-precision
// state. Each still has its own warp, validity, Welford update and decay.
kernel void video_trails_batch(FRW bgMean [[texture(0)]], FRW bgStats [[texture(1)]],
    FRW trailSum [[texture(2)]], FRW trailMeta [[texture(3)]],
    array<FRead,LR_VIDEO_BATCH_SIZE> luma [[texture(4)]], array<FRead,LR_VIDEO_BATCH_SIZE> chroma [[texture(10)]],
    constant LRLightTrailParams& p [[buffer(0)]], constant LRLinearizeParams* color [[buffer(1)]],
    device const float* rows [[buffer(2)]], device const WarpState* warp [[buffer(3)]],
    constant uint2& batch [[buffer(4)]], uint2 gid [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]) {
    uint2 evenSite=uint2(2u*gid.x,gid.y), oddSite=evenSite+uint2(1,0);
    float3 bg=p.frameIndex ? bgMean.read(gid).rgb : float3(0);
    float2 stats=p.frameIndex ? float2(bgStats.read(evenSite).r,bgStats.read(oddSite).r) : float2(0);
    float4 t(0);
    float2 meta(0);
    bool loaded=p.frameIndex==0, changed=loaded;
    float tau=p.tauTrailAbs;
    float2 centered=batchCenter(gid,luma[0],batch.y);
    for (uint i=0; i<batch.x; ++i) {
        bool aligned=(batch.y & (1u<<i))!=0;
        device const float* table=rows+i*LR_WIDE_HEIGHT*9;
        float4 input=batchPixel(luma[i],chroma[i],gid,color[i],table,warp[i],aligned,lane,centered);
        trailObservation(input,luma[i],chroma[i],gid,color+i,table,warp+i,aligned,
                         p,trailSum,trailMeta,bg,stats,t,meta,loaded,changed,tau);
    }
    bgMean.write(float4(bg,tau),gid);
    bgStats.write(float4(stats.x),evenSite);
    bgStats.write(float4(stats.y),oddSite);
    if (changed) {
        trailSum.write(t,gid);
        trailMeta.write(float4(meta.x),evenSite);
        trailMeta.write(float4(meta.y),oddSite);
    }
}

inline void smoothObservation(float4 input, thread float4& mu, thread float4& s,
                              constant LRMotionSmoothParams& p) {
    if (input.a>0) {
        float dy = dot(input.rgb-mu.rgb,p3Y);
        float w = 1;
        if (mu.w>=float(p.warmupFrames)) {
            float sigma = sqrt(max(p.readNoiseB,s.y/max(s.x-s.w/max(s.x,1.0f),1.0f)));
            float u = abs(dy)/(sigma*p.motionScale);
            if (p.estimator) {
                float f = saturate(1-u*u/(p.tukeyC*p.tukeyC));
                w = f*f;
            } else w = min(1.0f,p.huberK/max(u,1e-6f));
        }
        // Tukey downweights every nonzero residual, including ordinary
        // sensor noise. Only a zero-weight sample is a Tukey rejection.
        bool rejected = p.estimator != 0u ? w == 0.0f : w < 1.0f;
        s.z = rejected ? s.z+1.0f : 0.0f;
        if (s.z>float(p.rejectRunLimit)) { mu=float4(0); s=float4(0); w=1; }
        s.x += w;
        s.w += w*w;
        mu.rgb += (input.rgb-mu.rgb)*(w/s.x);
        mu.w += 1;
        s.y += w*dy*dot(input.rgb-mu.rgb,p3Y);
    }
}

kernel void video_smooth_batch(FRW meanTex [[texture(0)]], FRW varMeta [[texture(1)]],
    array<FRead,LR_VIDEO_BATCH_SIZE> luma [[texture(4)]], array<FRead,LR_VIDEO_BATCH_SIZE> chroma [[texture(10)]],
    constant LRMotionSmoothParams& p [[buffer(0)]], constant LRLinearizeParams* color [[buffer(1)]],
    device const float* rows [[buffer(2)]], device const WarpState* warp [[buffer(3)]],
    constant uint2& batch [[buffer(4)]], uint2 gid [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]) {
    float4 mu=p.frameIndex ? meanTex.read(gid) : float4(0);
    float4 s=p.frameIndex ? varMeta.read(gid) : float4(0);
    float2 centered=batchCenter(gid,luma[0],batch.y);
    for (uint i=0; i<batch.x; ++i) {
        float4 input=batchPixel(luma[i],chroma[i],gid,color[i],rows+i*LR_WIDE_HEIGHT*9,warp[i],
                                (batch.y & (1u<<i))!=0,lane,centered);
        smoothObservation(input,mu,s,p);
    }
    meanTex.write(mu,gid);
    varMeta.write(s,gid);
}

inline float median9(thread float* a) {
    for (int i=1;i<9;i++) {
        float t=a[i]; int j=i;
        while (j>0 && a[j-1]>t) { a[j]=a[j-1]; --j; }
        a[j]=t;
    }
    return a[4];
}
inline float localMedian(FRead t, uint2 g, int step) {
    float a[9];
    int k=0;
    for (int j=-1;j<=1;j++) for (int i=-1;i<=1;i++) {
        int2 q=int2(g)+step*int2(i,j);
        a[k++]=t.read(any(q<0) || any(q>=int2(t.get_width(),t.get_height())) ? g : uint2(q)).r;
    }
    return median9(a);
}
kernel void longexp_bulb_accumulate_ds(FRead rawLin [[texture(0)]], FRead darkSm [[texture(1)]],
    device const LRSparseDarkEntry* dSparse [[buffer(0)]], FRW sumHi [[texture(2)]], FRW sumLo [[texture(3)]],
    FRW wValid [[texture(4)]], FRW peakRaw [[texture(5)]],
    constant LRBulbParams& p [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    float2 acc = p.frameIndex ? float2(sumHi.read(gid).x,sumLo.read(gid).x) : float2(0);
    float n = p.frameIndex ? wValid.read(gid).x : 0;
    float2 uv = (float2(gid)+0.5f)/float2(float(p.width),float(p.height));
    float dark = readBilinearR32F(darkSm,uv*float2(64,48)-0.5f);
    uint index = gid.y*p.width+gid.x;
    uint begin=0, end=dSparse[0].linearIdx;
    while (begin<end) {
        uint mid=(begin+end)/2;
        if (dSparse[mid+1].linearIdx<index) begin=mid+1;
        else end=mid;
    }
    bool hot = begin<dSparse[0].linearIdx && dSparse[begin+1].linearIdx==index;
    float sampleValue = rawLin.read(gid).x;
    float med = localMedian(rawLin,gid,2);
    float sigma = sqrt(p.sigmaReadLin*p.sigmaReadLin+p.shotNoiseA*max(med,0.0f));
    if (hot) sampleValue -= dSparse[begin+1].darkRate*p.frameShutterSec*p.kappaDark;
    if ((hot && abs(sampleValue-med)>3*sigma) ||
        (p.kTempReject>0 && sampleValue>med+p.kTempReject*sigma &&
         (n>=2 && sampleValue>(acc.x+acc.y)/max(n,1.0f)+dark+p.kTempReject*sigma))) sampleValue=med;
    // Preserve the highest supported sensor code of ANY exposure. Dividing
    // the sum by N would hide a single clipped frame in a moving highlight.
    int2 q = int2(gid);
    int2 last = int2(p.width, p.height) - 1;
    constexpr int2 dx(1,0), dy(0,1);
    float4 axis(rawLin.read(bayer::reflectSite(q-dx,last)).x,rawLin.read(bayer::reflectSite(q+dx,last)).x,
                rawLin.read(bayer::reflectSite(q-dy,last)).x,rawLin.read(bayer::reflectSite(q+dy,last)).x);
    float4 diag(rawLin.read(bayer::reflectSite(q-dx-dy,last)).x,rawLin.read(bayer::reflectSite(q+dx+dy,last)).x,
                rawLin.read(bayer::reflectSite(q+dx-dy,last)).x,rawLin.read(bayer::reflectSite(q-dx+dy,last)).x);
    float measured = max(sampleValue,max(bayer::supported(axis),bayer::supported(diag)));
    if (p.frameIndex) measured = max(measured,peakRaw.read(gid).r);
    peakRaw.write(float4(measured),gid);
    float x = max((sampleValue-dark*p.kappaDark)*p.exposureScale,-p.kNegGuard*p.sigmaReadLin);
    acc=neumaierAdd(acc,x);
    sumHi.write(float4(acc.x),gid);
    sumLo.write(float4(acc.y),gid);
    wValid.write(float4(n+1),gid);
}

struct ResolveParams {
    uint4 flags; // style, display look, rotation, red site
    float4 gains;
    float3x3 matrix;
    float4 limits;
};
static_assert(sizeof(ResolveParams)==96, "ResolveParams stride");
static_assert(__builtin_offsetof(ResolveParams, matrix)==32, "ResolveParams matrix");
static_assert(__builtin_offsetof(ResolveParams, limits)==80, "ResolveParams limits");

inline float3 resolve(FRead a, FRead b, FRead c, FRead d, uint2 g, constant ResolveParams& p) {
    float4 base=a.read(g);
    if (p.flags.x==0) {
        float4 t=c.read(g);
        float dy=d.read(uint2(2u*g.x+1u,g.y)).r;
        if (t.w<=0) return base.rgb;
        if (p.flags.w!=0u) {
            if (dy<=dot(base.rgb,p3Y)) return base.rgb;
            return min(t.rgb*(dy/max(dot(t.rgb,p3Y),1e-6f)),float3(8.0f));
        }
        if (dy<=base.a) return base.rgb;
        float3 hue=t.rgb/max(t.w,1e-6f);
        float3 streak=hue*((dot(base.rgb,p3Y)+dy)/max(dot(hue,p3Y),1e-4f));
        return min(mix(base.rgb,streak,smoothstep(base.a,2.5f*base.a,dy)),float3(8.0f));
    }
    if (p.flags.x==1) return base.rgb;
    // Developing preview only. Sum a complete CFA cell, preserving
    // each color. Final and checkpoint resolves use demosaicBayer.
    uint2 q=g & ~uint2(1u);
    float4 cell(0.0f);
    for (uint i=0u;i<4u;i++) {
        uint2 k=q+uint2(i&1u,i>>1);
        cell[i^p.flags.w]=a.read(k).x+b.read(k).x;
    }
    return p.matrix*(float3(cell.x,0.5f*(cell.y+cell.z),cell.w)*p.gains.xyz);
}
kernel void resolve_snapshot(FRead a [[texture(0)]], FRead b [[texture(1)]], FRead c [[texture(2)]],
    FRead d [[texture(3)]], device float4* out [[buffer(0)]], constant ResolveParams& p [[buffer(1)]],
    uint2 g [[thread_position_in_grid]]) {
    out[g.y*a.get_width()+g.x]=float4(resolve(a,b,c,d,g,p),1);
}
struct LongVertex { float4 position [[position]]; float2 uv; };
fragment half4 developing(LongVertex v [[stage_in]], FRead a [[texture(0)]], FRead b [[texture(1)]],
    FRead c [[texture(2)]], FRead d [[texture(3)]], constant ResolveParams& p [[buffer(0)]]) {
    float2 t=v.uv;
    if (p.flags.z==1) t=float2(t.y,1-t.x);
    if (p.flags.z==2) t=1-t;
    if (p.flags.z==3) t=float2(1-t.y,t.x);
    uint2 dim(a.get_width(),a.get_height());
    uint2 g=min(uint2(saturate(t)*float2(dim)),dim-1);
    float3 rgb=bayer::tone(resolve(a,b,c,d,g,p),p.flags.y,float2(0));
    float3 s=float3x3(float3(1.22494f,-0.042057f,-0.019638f),
                      float3(-0.22494f,1.042057f,-0.078636f),float3(0,0,1.098274f))*rgb;
    return half4(half3(select(1.055f*pow(max(s,0.0f),float3(1.0f/2.4f))-0.055f,12.92f*s,s<=0.0031308f)),1);
}
kernel void long_master(device const float4* src [[buffer(0)]], device ushort4* pixels [[buffer(1)]],
    constant uint4& crop [[buffer(2)]], constant float4& style [[buffer(3)]],
    uint2 g [[thread_position_in_grid]]) {
    if (g.x>=crop.z || g.x+crop.x>=crop.w || g.y+crop.y>=LR_WIDE_HEIGHT) return;
    uint i=g.y*crop.z+g.x;
    float3 scene=src[(g.y+crop.y)*crop.w+g.x+crop.x].rgb*style.x;
    float3 rgb=bayer::tone(scene,uint(style.y),style.zw);
    float3 encoded=bayer::encodeP3(rgb);
    pixels[i]=ushort4(round(float4(saturate(encoded),bayer::gainCode(scene,rgb))*65535.0f));
}

kernel void gyro_luma(FRead y [[texture(0)]], FWrite dst [[texture(1)]],
    constant uint& ten [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    int2 q=int2(g)*2;
    if (!ten) {
        uint2 p=uint2(q);
        float sum=y.read(p).r+y.read(p+1u).r+y.read(p+uint2(0,1)).r+y.read(p+uint2(1,0)).r;
        dst.write(float4(sum*0.25f),g);
        return;
    }
    float f=unpack(y,q,ten).r+unpack(y,q+1,ten).r+
            unpack(y,q+int2(0,1),ten).r+unpack(y,q+int2(1,0),ten).r;
    dst.write(float4(f/(ten ? 4092.0f : 1020.0f)),g);
}
kernel void gyro_down(FRead src [[texture(0)]], FWrite dst [[texture(1)]], uint2 g [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]], uint2 extent [[threads_per_threadgroup]]) {
    // A 16x16 output group needs 35x35 inputs, including the binomial
    // apron. Two passes keep the original FP32 summation order.
    threadgroup float tile[1225];
    threadgroup float horizontal[560];
    uint2 size=uint2(src.get_width(),src.get_height());
    int2 start=int2(g-tid)*2-2;
    uint id=tid.y*extent.x+tid.x, count=extent.x*extent.y;
    constexpr float taps[5]={1.0f,4.0f,6.0f,4.0f,1.0f};
    for (uint j=id;j<1225u;j+=count) {
        int2 p=start+int2(j%35u,j/35u);
        tile[j]=src.read(clampU2(p,size)).r;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint j=id;j<560u;j+=count) {
        uint p=(j/16u)*35u+2u*(j%16u);
        float row=0;
        for (uint i=0;i<5u;i++) row+=taps[i]*tile[p+i];
        horizontal[j]=row;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float sum=0;
    for (uint j=0;j<5u;j++) sum+=taps[j]*horizontal[(2u*tid.y+j)*16u+tid.x];
    dst.write(float4(sum*(1.0f/256.0f)),g);
}

// Distribute 4096 samples over 16 independent threadgroups. Every SIMD
// group produces one of 128 rows. No pixel thread owns a matrix solve.
kernel void iclk_terms(FRead ref [[texture(0)]], FRead cur [[texture(1)]],
    device const float* rows [[buffer(0)]], device const WarpState& state [[buffer(1)]],
    constant uint4& params [[buffer(2)]], device float* terms [[buffer(3)]],
    uint k [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
    float2 level = float2(float(ref.get_width()),float(ref.get_height()));
    float2 dim = float2(float(params.x), float(params.y));
    // The odd final height is ceil(3024/32). Use the true decimation
    // factor and coordinate origin in both the warp and its Jacobian.
    float stepPx=float(params.w);
    float2 xy=round((float2(float(k%64),float(k/64))+0.5f)*(level-4)/64.0f)+1;
    float2 uv=(xy*stepPx+1.0f)/dim;
    float2 q=(warpPoint(uv,rows,state,dim)-0.5f)/stepPx;
    bool valid=all(isfinite(q)) && all(q>=1) && all(q<=level-2);
    uint2 at=clamp(uint2(xy),uint2(1),uint2(level)-2u);
    float err=valid ? readBilinearR32F(cur,q)-ref.read(at).r : 0.0f;
    float w=valid ? min(1.0f,0.06f/max(abs(err),1e-6f)) : 0.0f;
    device float* line=terms+(k/32u)*46u;
    float loss=simd_sum(w*err*err), support=simd_sum(w);
    if (lane==0) { line[44]=loss; line[45]=support; }
    // The fourth evaluation needs no gradient loads or Jacobian.
    if (params.z==3u) return;
    float dx=(ref.read(at+uint2(1,0)).r-ref.read(at-uint2(1,0)).r)*dim.x*(0.25f/stepPx);
    float dy=(ref.read(at+uint2(0,1)).r-ref.read(at-uint2(0,1)).r)*dim.y*(0.25f/stepPx);
    float2 u=uv*2-1;
    float r=dx*u.x+dy*u.y;
    float J[8]={dx,dy,dx*u.y,dy*u.x,dx*u.x+r,dy*u.y+r,-r*u.x,-r*u.y};
    int n=0;
    {
        for (int i=0;i<8;i++) {
            for (int j=i;j<8;j++) {
                float v=simd_sum(w*J[i]*J[j]);
                if (lane==0) line[n]=v;
                n++;
            }
            float rhs=simd_sum(w*J[i]*err);
            if (lane==0) line[36+i]=rhs;
        }
    }
}

kernel void iclk(device const float* terms [[buffer(0)]], device WarpState& state [[buffer(1)]],
    constant uint4& params [[buffer(2)]], uint tid [[thread_index_in_threadgroup]]) {
    threadgroup float scratch[184];
    if (tid<184u) {
        uint col=tid%46u, block=tid/46u;
        float sum=0;
        if (params.z!=3u || col>=44u)
            for (uint j=block;j<128u;j+=4u) sum+=terms[j*46u+col];
        scratch[tid]=sum;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid<46u) for(uint j=1;j<4;j++) scratch[tid]+=scratch[j*46u+tid];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid!=0) return;
    // correction is a trial until this evaluation. Compare only within
    // one level. A failed finer level keeps the coarser solution.
    if (params.z==0u) {
        state.best=state.correction;
        state.error=1e10f;
    }
    float error=scratch[44]/max(scratch[45],1.0f);
    if (!(scratch[45]>=128.0f) || !isfinite(error) || !(error<=state.error*1.001f)) {
        state.correction=state.best;
        return;
    }
    if (error<=state.error) {
        state.best=state.correction;
        state.error=error;
    }
    if (params.z==3u) { state.correction=state.best; return; }
    float h[8][8], rhs[8], diag[8];
    int n=0;
    for(int i=0;i<8;i++) {
        rhs[i]=scratch[36+i];
        for(int j=i;j<8;j++) {
            float v=scratch[n++];
            h[i][j]=v; h[j][i]=v;
        }
    }
    // Test the unregularized pivots. Damping before the rank test
    // disguises duplicate columns. Never form their product in FP32.
    float logDet=0.0f, largest=0.0f;
    for(int i=0;i<8;i++) largest=max(largest,h[i][i]);
    for(int i=0;i<8;i++) {
        for(int j=0;j<i;j++) {
            for(int k=0;k<j;k++) h[i][j]-=h[i][k]*h[j][k]*diag[k];
            h[i][j]/=diag[j];
            rhs[i]-=h[i][j]*rhs[j];
        }
        float v=h[i][i];
        for(int k=0;k<i;k++) v-=h[i][k]*h[i][k]*diag[k];
        if (!isfinite(v) || !(v>max(1e-6f,largest*1e-6f))) {
            state.correction=state.best;
            return;
        }
        logDet+=log(v);
        diag[i]=v;
    }
    if (!isfinite(logDet) || !(logDet>=log(1e-6f))) { state.correction=state.best; return; }
    for(int i=7;i>=0;i--) {
        rhs[i]/=diag[i];
        for(int k=i+1;k<8;k++) rhs[i]-=h[k][i]*rhs[k];
        if (!isfinite(rhs[i])) { state.correction=state.best; return; }
    }
    float3x3 inc(float3(1+rhs[4],rhs[3],rhs[6]),float3(rhs[2],1+rhs[5],rhs[7]),
                 float3(rhs[0],rhs[1],1-rhs[4]-rhs[5]));
    // Adjugate is the inverse up to a projective scale.
    float3x3 inv=transpose(float3x3(cross(inc[1],inc[2]),cross(inc[2],inc[0]),cross(inc[0],inc[1])));
    float3x3 update=state.correction*inv;
    float scale=determinant(update);
    if (!isfinite(scale) || !(scale>1e-6f)) { state.correction=state.best; return; }
    update=update*pow(scale,-1.0f/3.0f);
    if (!all(isfinite(update[0])) || !all(isfinite(update[1])) || !all(isfinite(update[2])) ||
        !(abs(update[2].z)>1e-6f)) { state.correction=state.best; return; }
    // The first proposal is not a verdict. A bad trial is rolled back
    // on evaluation. The final gate checks overlap and measured residual.
    state.correction=update;
}

inline uint registrationDrop(float support, float error, float postPx, float smear) {
    if (support<0.85f*4096.0f) return 3u;
    // A negative postPx means insufficient edges for a residual estimate.
    if (smear>4.0f && postPx>1.0f) return 1u;
    if (!isfinite(error) || error>=1e9f || !isfinite(postPx) || postPx>1.5f) return 2u;
    return 0u;
}

// Measure robust normal-flow error in sensor pixels on textured L1
// samples. Clip isolated moving subjects at four pixels. No division by
// noise-floor gradients, no displacement cutoff on an intermediate fit.
kernel void iclk_quality(FRead ref [[texture(0)]], FRead cur [[texture(1)]],
    device const float* rows [[buffer(0)]], device WarpState& state [[buffer(1)]],
    constant float& smear [[buffer(2)]], uint tid [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]], uint group [[simdgroup_index_in_threadgroup]]) {
    threadgroup float4 sums[8];
    float4 total(0);
    float2 dim=float2(4032,3024), level=dim*0.5f;
    for (uint k=tid;k<4096u;k+=256u) {
        float2 xy=round((float2(float(k%64),float(k/64))+0.5f)*(level-4)/64.0f)+1;
        float2 q=(warpPoint((xy*2+1)/dim,rows,state,dim)-0.5f)*0.5f;
        if (!all(isfinite(q)) || any(q<1) || any(q>level-2)) continue;
        total.w+=1;
        uint2 at=uint2(xy);
        float dx=ref.read(at+uint2(1,0)).r-ref.read(at-uint2(1,0)).r;
        float dy=ref.read(at+uint2(0,1)).r-ref.read(at-uint2(0,1)).r;
        float grad=0.25f*length(float2(dx,dy));
        if (grad<0.015f) continue;
        float base=ref.read(at).r;
        total.x+=min(4.0f,abs(cur.read(at).r-base)/grad);
        total.y+=min(4.0f,abs(readBilinearR32F(cur,q)-base)/grad);
        total.z+=1;
    }
    float4 part=float4(simd_sum(total.x),simd_sum(total.y),simd_sum(total.z),simd_sum(total.w));
    if (lane==0) sums[group]=part;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid!=0) return;
    float4 result=sums[0];
    for (uint j=1;j<8;j++) result+=sums[j];
    bool textured=result.z>=64;
    state.prePx=textured ? result.x/result.z : -1;
    state.postPx=textured ? result.y/result.z : -1;
    state.drop=registrationDrop(result.w,state.error,state.postPx,smear);
}

kernel void dark_copy(FRead src [[texture(0)]], device float* stack [[buffer(0)]],
                      constant uint& frame [[buffer(1)]], constant uint& raw [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
    if (frame>=5u) return;
    float3 value=src.read(g).rgb;
    stack[(frame*src.get_height()+g.y)*src.get_width()+g.x]=raw ? value.r : dot(value,p3Y);
}
kernel void dark_median(device const float* stack [[buffer(0)]], FWrite master [[texture(0)]],
                        uint2 g [[thread_position_in_grid]]) {
    uint pixels=master.get_width()*master.get_height();
    uint i=g.y*master.get_width()+g.x;
    float a[5];
    for(int k=0;k<5;k++) {
        float v=stack[i+k*pixels]; int j=k;
        while(j>0 && a[j-1]>v) { a[j]=a[j-1]; --j; }
        a[j]=v;
    }
    master.write(float4(a[2]),g);
}
kernel void dark_cells(FRead master [[texture(0)]], device float* smooth [[buffer(0)]],
    device float* sparse [[buffer(1)]], constant float& noise [[buffer(2)]],
    uint2 g [[thread_position_in_grid]]) {
    // 4032/64 and 3024/48 are both exactly 63. Each thread owns one cell.
    float sum=0, count=0;
    for(uint j=0;j<63;j++) for(uint i=0;i<63;i++) {
        uint2 at=g*63+uint2(i,j);
        float v=master.read(at).r;
        float a[9];
        int n=0;
        for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) {
            int2 p=int2(at)+2*int2(x,y);
            a[n++]=any(p<0) || any(p>=int2(4032,3024)) ? v : master.read(uint2(p)).r;
        }
        float m=median9(a);
        for(int k=0;k<9;k++) a[k]=abs(a[k]-m);
        bool hot=abs(v-m)>6*max(noise,1.4826f*median9(a));
        sparse[at.y*4032+at.x]=hot ? v-m : 0;
        sum+=hot ? m : v;
        count+=1;
    }
    smooth[g.y*64+g.x]=sum/count;
}
