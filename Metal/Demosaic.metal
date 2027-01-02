#include "BayerPipeline.h"
using namespace metal;

using Mosaic = texture2d<uint,access::read>;
inline float codeAtSite(Mosaic raw,int2 p,constant Calibration& c) {
    int2 last=int2(raw.get_width(),raw.get_height())-1;
    uint i=bayer::site(p);
    return (float(raw.read(bayer::reflectSite(p,last)).r)*c.gains.w-c.black[i])*c.reciprocalRange[i];
}

// The center is the actual CFA observation. Each other channel is the
// phase-balanced 3x3 mean. Clip before averaging so a hot site cannot
// dominate either of the opposed estimates.
inline float3 neighborhood(Mosaic raw,int2 p,constant Calibration& c) {
    float3 total(0),n(0);
    uint own=bayer::channel(p,c.geometry.z);
    for (int y=-1;y<=1;y++) for (int x=-1;x<=1;x++) {
        int2 q=p+int2(x,y);
        uint k=bayer::channel(q,c.geometry.z);
        if (k==own && (x || y)) continue;
        total[k]+=clamp(codeAtSite(raw,q,c),0.0f,c.limits.y);
        n[k]+=1.0f;
    }
    return total/n;
}
inline float inpaint(Mosaic raw,int2 p,float v,constant Calibration& c) {
    float clip=c.limits.y;
    if (v<clip) return v;
    uint k=bayer::channel(p,c.geometry.z),a=(k+1u)%3u,b=(k+2u)%3u;
    float3 u=neighborhood(raw,p,c),wb=c.gains.xyz;
    bool ca=u[a]>=clip-1e-6f, cb=u[b]>=clip-1e-6f;
    if (ca && cb) return clip*bayer::high(wb)/wb[k];
    float ref=ca ? u[b]*wb[b] : (cb ? u[a]*wb[a] : bayer::opposed(u[a]*wb[a],u[b]*wb[b]));
    // Local opposed offset from the nearest well exposed boundary on
    // each ray. Avoid global color transfer between unrelated highlights.
    float sum=0.0f,weight=0.0f;
    constexpr int2 rays[4]={int2(1,0),int2(-1,0),int2(0,1),int2(0,-1)};
    int2 last=int2(raw.get_width(),raw.get_height())-1;
    for (uint i=0u;i<4u;i++) for (int r=2;r<=16;r*=2) {
        int2 q=p+r*rays[i];
        if (any(q<0) || any(q>last)) break;
        float m=codeAtSite(raw,q,c);
        if (m>=c.limits.x || m<0.25f*clip) continue;
        float3 t=neighborhood(raw,q,c);
        if (bayer::high(t)>=c.limits.x) continue;
        float s=ca ? t[b]*wb[b] : (cb ? t[a]*wb[a] : bayer::opposed(t[a]*wb[a],t[b]*wb[b]));
        float w=1.0f/(float(r)*(0.03f+abs(ref-s)));
        weight+=w;
        sum+=w*(m*wb[k]-s);
        break;
    }
    return max(v,(ref+sum/max(weight,1e-8f))/wb[k]);
}

kernel void prepareBayer(Mosaic raw [[texture(0)]], texture2d<float,access::write> dst [[texture(1)]],
    constant Calibration& c [[buffer(0)]],uint2 g [[thread_position_in_grid]]) {
    float v=codeAtSite(raw,int2(g),c);
    dst.write(float4(inpaint(raw,int2(g),v,c)),g);
}

// Tile stride 26. A five-site halo includes the chroma neighbor,
// two samples for directional statistics and two for the Laplacian.
inline float lowPass(threadgroup const float* t,int i) {
    return (4.0f*t[i]+2.0f*(t[i-1]+t[i+1]+t[i-26]+t[i+26])+
            t[i-27]+t[i+27]+t[i-25]+t[i+25])*0.0625f;
}
inline float ratioTap(float g,float base,float nearLP,float eps) {
    return g*(1.0f+clamp((base-nearLP)/max(abs(base)+abs(nearLP),eps),-0.5f,0.5f));
}
inline float2 direction(threadgroup const float* t,int i,int d,float crossISO,float variance) {
    float a=t[i-d],b=t[i+d],center=t[i];
    float diff=abs(a-b)+abs(t[i-2*d]-center)+abs(t[i+2*d]-center);
    float estimate=0;
    float eps=sqrt(variance);
    float risk=0;
    if (crossISO<1.0f) {
        float lp=lowPass(t,i);
        float l=ratioTap(a,lp,lowPass(t,i-d),eps);
        float r=ratioTap(b,lp,lowPass(t,i+d),eps);
        float dl=abs(center-t[i-2*d])+eps,dr=abs(center-t[i+2*d])+eps;
        estimate=(dr*l+dl*r)/(dl+dr);
    }
    if (crossISO>0.0f) {
        // Directional LMMSE on signed G-C differences. The five
        // alternating observations estimate the local mean and power.
        float mean=0,energy=0,delta=0;
        for (int j=-2;j<=2;j++) {
            int k=i+j*d;
            float z=0.5f*(t[k-d]+t[k+d]-t[k])-0.25f*(t[k-2*d]+t[k+2*d]);
            if ((j&1)!=0) z=-z;
            if (j==0) delta=z;
            mean+=z;
            energy+=z*z;
        }
        mean*=0.2f;
        float power=max(0.0f,0.2f*energy-mean*mean-0.875f*variance);
        float shrink=power/(power+0.875f*variance);
        risk=shrink*variance;
        estimate=mix(estimate,center+mean+shrink*(delta-mean),crossISO);
    }
    return float2(estimate,diff*diff+variance+risk);
}
inline float greenVariance(threadgroup const float* t,int i,float g,float2 noise) {
    float mean4=0.25f*(t[i-1]+t[i+1]+t[i-26]+t[i+26]);
    return max(1e-12f,g*g*noise.y+g*noise.x*max(mean4,0.0f));
}
inline float greenAt(threadgroup const float* t,int i,float iso,float variance) {
    float2 h=direction(t,i,1,iso,variance),v=direction(t,i,26,iso,variance);
    float w=h.y/(h.y+v.y);
    float g=mix(h.x,v.x,w*w/(w*w+(1-w)*(1-w)));
    float lo=min(min(t[i-1],t[i+1]),min(t[i-26],t[i+26]));
    float hi=max(max(t[i-1],t[i+1]),max(t[i-26],t[i+26]));
    // A diagonal two-level neutral step has no flat interpolation
    // axis. Snap only the green estimate, and only with independent
    // green AND opposite-color measurements supporting the same level.
    float c=t[i],span=hi-lo;
    float greenError=min(abs(c-lo),abs(c-hi));
    float oppositeError=min(min(abs(t[i-27]-c),abs(t[i+27]-c)),
                            min(abs(t[i-25]-c),abs(t[i+25]-c)));
    // The two directional estimates share the same noisy center.
    // In stationary regions use the BLUE of four independent green
    // observations to avoid counting that center twice.
    float same=max(max(abs(c-t[i-2]),abs(c-t[i+2])),max(abs(c-t[i-52]),abs(c-t[i+52])));
    float sigma=sqrt(variance);
    float stationary=1.0f-smoothstep(7.0f*sigma,14.0f*sigma,max(0.5f*same,span));
    float mean=0.25f*(t[i-1]+t[i+1]+t[i-26]+t[i+26]);
    g=mix(g,mean,min(1.0f,1.5f*iso)*stationary);
    float tolerance=min(0.02f*span,2.0f*sigma);
    float agree=1.0f-smoothstep(tolerance,max(tolerance*2.0f,1e-7f),max(greenError,oppositeError));
    // Retain a corroborated neutral step even inside the noise transition.
    float support=max(1.0f-stationary,smoothstep(3.0f*sigma,5.0f*sigma,span));
    float stepWeight=smoothstep(0.01f,0.05f,span)*agree*support;
    return mix(clamp(g,lo,hi),c,stepWeight);
}
// On Wide the bias depends on local signal, even at base ISO. Gate by
// the signal/noise ratio of the whole CFA neighborhood, not the center
// sample (which would select positive and negative errors differently).
inline float shadowMatch(threadgroup const float* t,int i,uint red,float2 noise,float floorSigma) {
    if (red!=3u) return 0.0f;
    float v=abs(lowPass(t,i));
    float sigma=max(0.4f*floorSigma,sqrt(max(1e-12f,noise.y+noise.x*v)));
    return 1.0f-smoothstep(3.0f*sigma,6.0f*sigma,v);
}
inline float wideGreen(threadgroup const float* t,int i,float iso,float variance,float shadow,float floorSigma,float2 noise,float match) {
    float g=greenAt(t,i,iso,variance);
    if (iso>=1.0f && match==0.0f) return g;
    float a=t[i-1],b=t[i+1],c=t[i-26],d=t[i+26];
    float span=max(max(a,b),max(c,d))-min(min(a,b),min(c,d));
    float s=max(floorSigma*0.4f,sqrt(max(1e-12f,noise.y+noise.x*max(0.0f,0.25f*(a+b+c+d)))));
    float flat=1.0f-smoothstep(5.0f*s,9.0f*s,span);
    // Opposite high-frequency phases do not resolve an edge direction.
    float gradient=max(abs(a-b),abs(c-d));
    float texture=smoothstep(2.5f*s,3.5f*s,span)*(1.0f-smoothstep(0.95f*span,span+1e-6f,gradient));
    // At corners and crossing fine detail neither axis is a stable ratio
    // reference. Use equal CFA phase weights only when BOTH axial changes
    // exceed the noise floor. An isolated straight step retains its direction.
    float crossing=smoothstep(4.0f*s,8.0f*s,span)*
                   smoothstep(s,4.0f*s,min(abs(a-b),abs(c-d)))*
                   smoothstep(0.0f,min(s,0.04f*span)+1e-7f,abs(g-t[i]));
    float w=max(shadow*flat,(1.0f-iso)*max(texture,crossing));
    float mean=0.25f*(a+b+c+d);
    float estimate=iso>=1.0f ? g : mix(g,mean,w);
    if (match==0.0f || flat>=1.0f || abs(g-t[i])<=1e-6f) return estimate;
    // Restore axial support in textured regions. The Malvar green estimate
    // is bounded by observed greens, with one quarter of the directional
    // estimate retained. Never extend the envelope at a resolved step.
    float center=t[i]-0.25f*(t[i-2]+t[i+2]+t[i-52]+t[i+52]);
    float bounded=clamp(mean+0.5f*center,min(min(a,b),min(c,d)),max(max(a,b),max(c,d)));
    return mix(estimate,bounded,match*(1.0f-flat)*0.75f);
}
// At an observed green, use the four diagonal greens plus the center.
// 0.4 + 4*0.15 = 1 and 0.4² + 4*0.15² = 1/4, matching the four axial
// observations at R/B. Preserve resolved edges and the signed noise floor.
inline float measuredGreen(threadgroup const float* t,int i,float strength,float2 noise,float floorSigma,float match) {
    float g=t[i];
    if (strength<=0.0f) return g;
    float a=t[i-27],b=t[i+27],c=t[i-25],d=t[i+25];
    float pooled=0.4f*g+0.15f*(a+b+c+d);
    float sigma=max(floorSigma,sqrt(max(1e-12f,noise.y+noise.x*max(pooled,0.0f))));
    float span=max(max(abs(g-a),abs(g-b)),max(abs(g-c),abs(g-d)));
    float edge=smoothstep(5.0f*sigma,9.0f*sigma,span);
    if (match==0.0f) return mix(g,pooled,strength*(1.0f-edge));
    // Residual diagonal noise at the measured phase survives the tone
    // shoulder. Limit the extra support to a quarter of the matched filter
    // and exclude steps corroborated on both diagonals.
    float gradient=max(abs(a-b),abs(c-d));
    float change=smoothstep(0.4f*span,span+1e-6f,gradient);
    float level=max(min(abs(g-a),abs(g-b)),min(abs(g-c),abs(g-d)));
    float unresolved=smoothstep(0.02f*span,0.04f*span+1e-7f,level);
    return mix(g,pooled,max(strength*(1.0f-edge),match*0.25f*change*unresolved));
}
// limits.z is 2.5 * BayerCalibration.readNoise(ISO). Within this range
// the square law is invertible. Keep both adjoining calibrations intact.
inline float widePhaseWeight(constant Calibration& c) {
    // RawDeveloper marks Wide stills on the demosaic copy only. An
    // odd/odd crop can put Ultra Wide red at the very same CFA site.
    if ((c.geometry.w & 0x80000000u)==0u || c.geometry.z!=3u) return 0.0f;
    float relative=c.limits.z/0.001875f;
    float sensitivity=100.0f*relative*relative;
    return smoothstep(126.0f,140.0f,sensitivity)*(1.0f-smoothstep(175.0f,199.0f,sensitivity));
}

// Central differences two pixels apart compare like CFA sites. In a
// resolved stripe or soft edge, the local gradients share one direction
// even at a crest. A 2x2 phase offset alone contributes no gradient.
inline float resolvedDetail(threadgroup const float* t,int i,float variance) {
    float xx=0.0f,xy=0.0f,yy=0.0f;
    // Measure structure around the 3x3 correction. Each quadrant
    // contributes eight gradient pairs. The outermost tap is four
    // sites away, inside the green halo.
    for (int y=-3;y<=3;y++) for (int x=-3;x<=3;x++) {
        if (x==0 || y==0 || (abs(x)==1 && abs(y)==1)) continue;
        int j=i+y*26+x;
        float dx=t[j+1]-t[j-1],dy=t[j+26]-t[j-26];
        xx+=dx*dx;
        xy+=dx*dy;
        yy+=dy*dy;
    }
    // Each of 32 two-site differences contributes two noise variances.
    // Require 2-4 times that energy across the feature, allowing up to
    // 1.5-2 times the expected noise along it.
    float gap=sqrt((xx-yy)*(xx-yy)+4.0f*xy*xy);
    float minor=max(0.0f,0.5f*(xx+yy-gap));
    float major=xx+yy-minor;
    float detailWeight=smoothstep(128.0f*variance,256.0f*variance,major)*
                   (1.0f-smoothstep(96.0f*variance,128.0f*variance,minor));
    if (detailWeight>=1.0f) return 1.0f;

    // A steep, slightly slanted step can turn the sampled gradient at
    // its crest. Check for two distinct, locally uniform sides beyond
    // the transition, using only the existing halo.
    float sigma=sqrt(variance);
    for (int axis=0;axis<2;axis++) {
        int offset=axis==0 ? 3 : 78,side=axis==0 ? 26 : 1;
        float l=t[i-offset],r=t[i+offset];
        float flatL=max(abs(l-t[i-offset+side]),abs(l-t[i-offset-side]));
        float flatR=max(abs(r-t[i+offset+side]),abs(r-t[i+offset-side]));
        float stepWeight=smoothstep(4.0f*sigma,8.0f*sigma,abs(r-l))*
                         (1.0f-smoothstep(0.75f*sigma,1.5f*sigma,max(flatL,flatR)));
        detailWeight=max(detailWeight,stepWeight);
    }
    return detailWeight;
}

// On the green lattice the axial mean has response (cos x + cos y)/2.
// Half center + half diagonal mean gives (1 + cos x cos y)/2. They
// agree along either axis and both cancel an alternating phase. Keep
// the existing directional solution on coherent steps and highlights.
inline float phaseGreen(threadgroup const float* t,int i,uint ch,float g,
                        constant Calibration& c,float2 noise,float strength) {
    float x=t[i];
    if (strength<=0.0f || x>=c.limits.x*c.gains[ch]) return g;
    float level=lowPass(t,i);
    if (level>=0.65f) return g;
    float a=t[i-1],b=t[i+1],d=t[i-26],e=t[i+26];
    float a1=t[i-25],b1=t[i+25],d1=t[i-27],e1=t[i+27];
    float mean=0.25f*(a+b+d+e);
    float dg=0.25f*(a1+b1+d1+e1);
    float variance=max(1e-12f,noise.y+noise.x*max(0.0f,level));
    float detail=resolvedDetail(t,i,variance);
    if (detail>=1.0f) return g;
    float s=sqrt(variance);
    float lap=ch==1u ? abs(x-dg) : 0.5f*abs(a+b-d-e);
    float slope=ch==1u ? max(abs(a1-b1),abs(d1-e1)) : max(abs(a-b),abs(d-e));
    float w=1.0f-smoothstep(1.0f,2.0f,slope/(10.0f*(s+lap)));
    // Retain an extra 3.5% of the measured site near the noise floor.
    float diagonal=0.5f-0.035f*(1.0f-smoothstep(10.0f*s,19.0f*s,level));
    float target=ch==1u ? mix(x,dg,diagonal) : mean;
    // A resolved two-level step has no third level anywhere in the 3x3
    // support, even when only a diagonal neighbor crosses the boundary.
    float lo=min(min(a,b),min(d,e)),hi=max(max(a,b),max(d,e));
    lo=min(lo,min(min(a1,b1),min(d1,e1)));
    hi=max(hi,max(max(a1,b1),max(d1,e1)));
    float range=hi-lo;
    float third=max(min(a-lo,hi-a),min(b-lo,hi-b));
    third=max(third,max(min(d-lo,hi-d),min(e-lo,hi-e)));
    third=max(third,max(min(a1-lo,hi-a1),min(b1-lo,hi-b1)));
    third=max(third,max(min(d1-lo,hi-d1),min(e1-lo,hi-e1)));
    third=max(third,min(abs(x-lo),abs(x-hi)));
    float edge=smoothstep(2.0f*s,4.0f*s,range)*(1.0f-smoothstep(0.01f*range,0.04f*range+1.e-7f,third));
    // Fade only over the last fifth of the signal range below the
    // highlight guard. A broad fade leaves partially matched phases.
    float protect=max(edge,smoothstep(0.52f,0.65f,level));
    return mix(g,target,strength*w*(1.0f-detail)*(1.0f-protect));
}

inline float2 differencePair(threadgroup const float* t,threadgroup const float* green,
                             int i,int d,float eps) {
    float l=green[i-d],r=green[i+d],g=green[i];
    float a=eps+abs(g-l),b=eps+abs(g-r);
    float w=a/(a+b);
    w=w*w/(w*w+(1-w)*(1-w));
    return float2(mix(t[i-d]-l,t[i+d]-r,w),abs(l-r)+abs(t[i-d]-t[i+d])+eps);
}

// The eleven-tap binomial has equal mass (512) on each parity. Estimate
// color differences on independent CFA observations in the existing halo.
// Project chroma corrections off camera-space P3 luminance. The high-ISO
// Wide path separately matches flat-field luminance noise across phases.
inline float2 chromaRow(threadgroup const float* t,int i) {
    constexpr float k[11]={1,10,45,120,210,252,210,120,45,10,1};
    float2 row(0);
    for (int x=-5;x<=5;x++) row[x&1]+=k[x+5]*t[i+x];
    return row;
}

inline float fringeSupport(threadgroup const float* t,int i,uint site,constant Calibration& c) {
    float3 wb=c.gains.xyz;
    float nearby=0.0f;
    constexpr int dirs[4]={-26,-1,1,26};
    for (int j=0;j<4;j++) {
        int d=dirs[j];
        uint adjacent=site^(j==0 || j==3 ? 2u : 1u);
        float gain=wb[adjacent==3u ? 2u : min(adjacent,1u)];
        float a=t[i+d]/gain,b=t[i+3*d]/gain;
        nearby=max(nearby,min(a,b));
    }
    float center=t[i]/wb[site==3u ? 2u : min(site,1u)];
    return smoothstep(c.limits.x,c.limits.y,nearby)*smoothstep(0.22f,0.55f,nearby-center);
}

inline float3 cleanChroma(threadgroup const float* t,threadgroup const float2* rows,
                          int i,uint site,float3 rgb,
                          constant Calibration& c,float2 noise) {
    float sigma=sqrt(max(1e-12f,noise.y+noise.x*max(rgb.g,0.0f)));
    float limit=max(c.limits.z,2.0f*sigma);
    float spread=max(max(abs(t[i]-t[i-2]),abs(t[i]-t[i+2])),
                     max(abs(t[i]-t[i-52]),abs(t[i]-t[i+52])));
    // Guard the whole binomial support. A step three to five pixels
    // away can be invisible to the inner cross yet contaminate one phase.
    float outer=max(max(abs(t[i-135]-t[i-27]),abs(t[i+135]-t[i+27])),
                    max(abs(t[i-125]-t[i-25]),abs(t[i+125]-t[i+25])));
    outer=max(outer,max(max(abs(t[i-4]-t[i]),abs(t[i+4]-t[i])),
                        max(abs(t[i-104]-t[i]),abs(t[i+104]-t[i]))));
    spread=max(spread,outer);
    float amount=mix(c.geometry.z==0u ? 0.75f : 0.35f,1.0f,c.optics.noise.z);
    float w=amount*(1.0f-smoothstep(5.0f*limit,10.0f*limit,spread));
    float3 delta(0);
    if (w>0.0f) {
        constexpr float k[11]={1,10,45,120,210,252,210,120,45,10,1};
        float4 sites(0);
        for (int y=-5;y<=5;y++) {
            float2 row=rows[y*16];
            uint parity=site^uint((y&1)*2);
            sites[parity]+=row.x*k[y+5];
            sites[parity^1u]+=row.y*k[y+5];
        }
        float3 local=float3(sites.x,0.5f*(sites.y+sites.z),sites.w)*(1.0f/262144.0f);
        float3 diff=local-rgb;
        float disagreement=max(abs(diff.r-diff.g),abs(diff.b-diff.g));
        w*=1.0f-smoothstep(4.0f*limit,8.0f*limit,disagreement);
        delta=w*diff;
    }
    float3 luma=float3(dot(c.transform*float3(1,0,0),bayer::p3Luma),
                       dot(c.transform*float3(0,1,0),bayer::p3Luma),
                       dot(c.transform*float3(0,0,1),bayer::p3Luma));
    luma/=max(dot(luma,float3(1)),1e-6f);
    float3 result=rgb+delta-dot(delta,luma);
    // In flat high-ISO regions the measured red or blue contributes
    // extra luma variance only at its own phase. Carry the matched green
    // detail through the same local color estimate, preserving R-G and B-G.
    result+=max(c.optics.noise.w,(1.0f-c.optics.noise.z)*shadowMatch(t,i,c.geometry.z,noise,c.limits.z))*w*(rgb.g-result.g);
    float3 p3=c.transform*result;
    float purple=min(p3.r,p3.b)-p3.g;
    if (purple>0.0f) {
        // Require a supported near-clipped pair on one ray, never a
        // lone hot pixel or a uniformly purple patch.
        float edge=fringeSupport(t,i,site,c);
        // A clipped ray at an observed green can also support the adjacent
        // reconstructed pixel. Share only evidence, never corrected RGB.
        // Leave the center gate at full strength, taper across one CFA pitch.
        if (c.geometry.z==3u && c.optics.noise.z<1.0f && edge<0.75f) {
            constexpr int offsets[4]={-26,26,-1,1};
            for (int j=0;j<4;j++) {
                float support=fringeSupport(t,i+offsets[j],site^(j<2 ? 2u : 1u),c);
                edge=max(edge,0.75f*(1.0f-c.optics.noise.z)*support);
            }
        }
        float mask=smoothstep(0.015f,0.09f,purple/max(0.05f,dot(p3,bayer::p3Luma)));
        result=mix(result,float3(dot(result,luma)),0.88f*mask*edge);
    }
    return result;
}

kernel void demosaicBayer(texture2d<float,access::read> hi [[texture(0)]],
    texture2d<float,access::read> lo [[texture(1)]],texture2d<float,access::write> rgb [[texture(2)]],
    constant Calibration& c [[buffer(0)]],constant float& frames [[buffer(1)]],
    uint2 g [[thread_position_in_grid]],uint2 tid [[thread_position_in_threadgroup]],
    uint2 size [[threads_per_threadgroup]]) {
    threadgroup float t[676],green[676];
    threadgroup float2 rows[416];
    int2 origin=int2(g-tid)-5;
    int2 last=int2(hi.get_width(),hi.get_height())-1;
    uint id=tid.x+tid.y*size.x,stepCount=size.x*size.y;
    for (uint j=id;j<676u;j+=stepCount) {
        int2 q=origin+int2(j%26u,j/26u);
        // The last non-uniform threadgroup on small test gates
        // only uses its own five-pixel halo.
        q=clamp(q,-last,2*last);
        uint2 at=bayer::reflectSite(q,last);
        float value=hi.read(at).r;
        if (frames>0.0f) value=(value+lo.read(at).r)/frames;
        t[j]=value*c.gains[bayer::channel(q,c.geometry.z)];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // 16 columns and 26 rows include the five-site vertical halo.
    // Horizontal pairs are shared by up to eleven output pixels.
    for (uint j=id;j<416u;j+=stepCount)
        rows[j]=chromaRow(t,int((j/16u)*26u+j%16u)+5);
    float2 noise=c.optics.noise.xy/max(1.0f,frames);
    // 0.0075 = 2.5 * readNoise(1600). The higher-ISO variance ramp and
    // multi-frame reconstruction keep their original edge response.
    float match=frames==0.0f && c.geometry.z==3u && c.limits.z<0.0075f ? c.optics.noise.w : 0.0f;
    float phase=frames==0.0f && hi.get_width()==4032u && hi.get_height()==3024u
        ? widePhaseWeight(c) : 0.0f;
    for (uint j=id;j<324u;j+=stepCount) {
        int2 q=int2(j%18u,j/18u)+4;
        int i=q.y*26+q.x;
        uint channel=bayer::channel(origin+q,c.geometry.z);
        float shadow=(1.0f-c.optics.noise.z)*shadowMatch(t,i,c.geometry.z,noise,c.limits.z);
        float localMatch=t[i]<c.limits.x*c.gains[channel] ? match : 0.0f;
        float estimate=channel==1u ? measuredGreen(t,i,max(shadow,c.optics.noise.w),noise,c.limits.z,localMatch) :
            (c.geometry.z==3u ? wideGreen(t,i,c.optics.noise.z,greenVariance(t,i,c.gains[channel],noise),shadow,c.limits.z,noise,localMatch) :
             greenAt(t,i,c.optics.noise.z,greenVariance(t,i,c.gains[channel],noise)));
        green[i]=phaseGreen(t,i,channel,estimate,c,noise,phase);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    int i=(int(tid.y)+5)*26+int(tid.x)+5;
    uint site=bayer::site(int2(g))^c.geometry.z;
    float G=green[i];
    float eps=max(1e-6f,sqrt(noise.y+noise.x*max(G,0.0f)));
    float3 out;
    if (site==1u || site==2u) {
        float h=G+differencePair(t,green,i,1,eps).x;
        float v=G+differencePair(t,green,i,26,eps).x;
        out=site==1u ? float3(h,G,v) : float3(v,G,h);
    } else {
        float2 a=differencePair(t,green,i,27,eps),b=differencePair(t,green,i,25,eps);
        float opposite=G+mix(a.x,b.x,a.y/(a.y+b.y));
        out=site==0u ? float3(t[i],G,opposite) : float3(opposite,G,t[i]);
    }
    // On the noise floor prefer the symmetric differences. Directional
    // weights correlated with a noisy center can otherwise bias luma.
    float bound=max(c.limits.z,eps);
    float contrast=max(max(abs(green[i-1]-G),abs(green[i+1]-G)),
                       max(abs(green[i-26]-G),abs(green[i+26]-G)));
    float flat=max(shadowMatch(t,i,c.geometry.z,noise,c.limits.z),min(1.0f,1.5f*c.optics.noise.z))*(1.0f-smoothstep(4.0f*bound,8.0f*bound,contrast));
    if (flat>0.0f) {
        float3 symmetric;
        if (site==1u || site==2u) {
            float h=G+0.5f*(t[i-1]-green[i-1]+t[i+1]-green[i+1]);
            float v=G+0.5f*(t[i-26]-green[i-26]+t[i+26]-green[i+26]);
            symmetric=site==1u ? float3(h,G,v) : float3(v,G,h);
        } else {
            float o=G+0.25f*(t[i-25]-green[i-25]+t[i+25]-green[i+25]+
                             t[i-27]-green[i-27]+t[i+27]-green[i+27]);
            symmetric=site==0u ? float3(t[i],G,o) : float3(o,G,t[i]);
        }
        out=mix(out,symmetric,flat);
    }
    out=cleanChroma(t,rows+(tid.y+5u)*16u+tid.x,i,site,out,c,noise);
    rgb.write(float4(out*max(frames,1.0f),1),g);
}

kernel void developBayer(texture2d<float,access::read> camera [[texture(0)]],
    texture2d<float,access::write> target [[texture(1)]],constant Calibration& c [[buffer(0)]],
    device float4* samples [[buffer(1)]],uint2 at [[thread_position_in_grid]]) {
    float3 linear=c.transform*bayer::lens(camera,at+c.geometry.xy,c.optics);
    if (at.x%15u==0u && at.y%15u==0u) {
        uint stride=(target.get_width()+14u)/15u;
        samples[(at.y/15u)*stride+at.x/15u]=float4(linear,1);
    }
    float scale=dot(c.transform*float3(1),bayer::p3Luma)/c.limits.w;
    float2 noise=c.optics.noise.xy*float2(scale,scale*scale);
    float3 display=bayer::tone(linear/c.limits.w,c.geometry.w,noise);
    target.write(float4(bayer::encodeP3(display),bayer::gainCode(linear/c.limits.w,display)),at);
}

kernel void resolveBayer(texture2d<float,access::read> camera [[texture(0)]],
    device float4* out [[buffer(0)]],constant Calibration& c [[buffer(1)]],
    uint2 g [[thread_position_in_grid]]) {
    float3 linear=c.transform*bayer::lens(camera,g,c.optics);
    out[g.y*camera.get_width()+g.x]=float4(linear,1);
}

kernel void highlightRamp(device float4* out [[buffer(0)]],uint i [[thread_position_in_grid]]) {
    float x=float(i)/8191.0f;
    float3 v=bayer::tone(float3(exp2(16.5f*x-12.47393f)),1u,float2(0));
    out[i]=float4(v,bayer::opposed(x,x));
}
