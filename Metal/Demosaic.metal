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
    float stationary=1.0f-smoothstep(3.0f*sigma,6.0f*sigma,max(same,span));
    float mean=0.25f*(t[i-1]+t[i+1]+t[i-26]+t[i+26]);
    g=mix(g,mean,iso*stationary);
    float tolerance=min(0.02f*span,2.0f*sigma);
    float agree=1.0f-smoothstep(tolerance,max(tolerance*2.0f,1e-7f),max(greenError,oppositeError));
    float stepWeight=smoothstep(0.01f,0.05f,span)*agree*(1.0f-stationary);
    return mix(clamp(g,lo,hi),c,stepWeight);
}
inline float2 differencePair(threadgroup const float* t,threadgroup const float* green,
                             int i,int d,float eps) {
    float l=green[i-d],r=green[i+d],g=green[i];
    float a=eps+abs(g-l),b=eps+abs(g-r);
    float w=a/(a+b);
    w=w*w/(w*w+(1-w)*(1-w));
    return float2(mix(t[i-d]-l,t[i+d]-r,w),abs(l-r)+abs(t[i-d]-t[i+d])+eps);
}

kernel void demosaicBayer(texture2d<float,access::read> hi [[texture(0)]],
    texture2d<float,access::read> lo [[texture(1)]],texture2d<float,access::write> rgb [[texture(2)]],
    constant Calibration& c [[buffer(0)]],constant float& frames [[buffer(1)]],
    uint2 g [[thread_position_in_grid]],uint2 tid [[thread_position_in_threadgroup]],
    uint2 size [[threads_per_threadgroup]]) {
    threadgroup float t[676],green[676];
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
    float2 noise=c.optics.noise.xy/max(1.0f,frames);
    for (uint j=id;j<324u;j+=stepCount) {
        int2 q=int2(j%18u,j/18u)+4;
        int i=q.y*26+q.x;
        float variance=max(1e-12f,noise.y+noise.x*max(t[i],0.0f));
        green[i]=bayer::channel(origin+q,c.geometry.z)==1u ? t[i] :
            greenAt(t,i,c.optics.noise.z,variance);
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
    target.write(float4(bayer::encodeP3(display),1),at);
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
