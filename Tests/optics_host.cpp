// Clang SIMD shim for arithmetic extracted by build13_host.py.
// No substitute for Apple's MSL type checker, dispatch or GPU timing.
#include <algorithm>
#include <cmath>
#include <cstdint>
#define constant const
#define threadgroup
using std::abs;
using std::min;
using std::max;
using std::pow;
using std::sqrt;
using std::exp2;
using std::log2;
using std::isfinite;
using uint=unsigned;
using int2=int __attribute__((ext_vector_type(2)));
using uint2=uint __attribute__((ext_vector_type(2)));
using uint4=uint __attribute__((ext_vector_type(4)));
using float2=float __attribute__((ext_vector_type(2)));
using float3=float __attribute__((ext_vector_type(3)));
using float4=float __attribute__((ext_vector_type(4)));
struct float3x3 {
    float3 a,b,c;
    float3x3()=default;
    float3x3(float3 x,float3 y,float3 z):a(x),b(y),c(z){}
    float3 operator*(float3 p) const{return a*p.x+b*p.y+c*p.z;}
};
float3 v3(float x,float y,float z){return {x,y,z};}
float3 v3(float x){return (float3)x;}
float dot(float3 a,float3 b){return a.x*b.x+a.y*b.y+a.z*b.z;}
float saturate(float x){return std::clamp(x,0.f,1.f);}
float3 saturate(float3 a){return {saturate(a.x),saturate(a.y),saturate(a.z)};}
float3 max(float3 a,float b){return {max(a.x,b),max(a.y,b),max(a.z,b)};}
float3 clamp(float3 a,float l,float h){return {std::clamp(a.x,l,h),std::clamp(a.y,l,h),std::clamp(a.z,l,h)};}
float clamp(float a,float l,float h){return std::clamp(a,l,h);}
float smoothstep(float l,float h,float v){float t=saturate((v-l)/(h-l));return t*t*(3-2*t);}
template<class T> T mix(T a,T b,float f){return a+(b-a)*f;}
float3 log2(float3 a){return {log2(a.x),log2(a.y),log2(a.z)};}
float3 pow(float3 a,float3 b){return {pow(a.x,b.x),pow(a.y,b.y),pow(a.z,b.z)};}
float3 select(float3 a,float3 b,decltype(a<b) c){return c?b:a;}
auto isfinite(float3 a){return (a==a) & (__builtin_elementwise_abs(a)<=3.4028234e38f);}
#define float3(...) v3(__VA_ARGS__)
#define float2(...) float2{__VA_ARGS__}
#define float4(...) float4{__VA_ARGS__}
struct Mosaic {
    const uint16_t* src;
    int width,height;
    uint4 read(uint2 p) const {return {src[p.y*width+p.x],0,0,0};}
    int get_width() const {return width;}
    int get_height() const {return height;}
};
bool any(int2 a){return a.x||a.y;}
int2 abs(int2 a){return __builtin_elementwise_abs(a);}
#define uint2(a) __builtin_convertvector(a,uint2)
#define int2(...) int2{__VA_ARGS__}
// INSERT
#undef int2
#ifdef _WIN32
#define API extern "C" __declspec(dllexport)
#else
#define API extern "C"
#endif
API void gainCodes(float *scene,float *base,float *out,int n,float scale){
    for(int i=0;i<n;i++){
        float3 s={scene[3*i],scene[3*i+1],scene[3*i+2]};
        out[i]=bayer::gainCode(s*scale,(float3)base[i]);
    }
}
API void curve(float *inputs,float *outputs,int n,uint look){
    for(int i=0;i<n;i++){
        float3 a={inputs[3*i],inputs[3*i+1],inputs[3*i+2]};
        float2 noise=look==4 ? float2{0.000462403f,1.04298e-6f} : float2{0,0};
        auto b=bayer::tone(a,look==4 ? 1u : look,noise);
        auto hdr=b*bayer::hdrGain(a,b);
        for(int j=0;j<3;j++){outputs[6*i+j]=b[j];outputs[6*i+j+3]=hdr[j];}
    }
}
API void optics(float *params,float *out,float r,float alpha){
    OpticalParams o{};
    for(int j=0;j<4;j++){
        o.k0[j]=params[j];o.k1[j]=params[j+4];o.k2[j]=params[j+8];
        o.radial[j]=params[j+15];
    }
    o.k3={params[12],params[13],params[14],1};
    o.warp.w=1;
    o.vignette.x=params[19];o.tangent.w=alpha;
    out[0]=bayer::pull(r,o);out[1]=bayer::falloff(r*r,o);
    auto w=bayer::cubic(r);
    for(int i=0;i<4;i++)out[2+i]=w[i];
}
// A non-null profile selects the shader's tile phase, real transform and
// continuous noise weight. Keep the historical mode oracle reproducible.
API void developForLens(float *src,float *dest,int width,int height,uint red,float iso,float variance,
                        float shot,float r,float b,float limit,int mode,const float *profile,bool wideStill){
    Calibration c{};
    c.transform=float3x3(v3(1,0,0),v3(0,1,0),v3(0,0,1));
    c.geometry.z=red;c.gains={r,1,b,1};c.limits={.78353f,.83354f,limit,1};c.optics.noise.z=iso;c.optics.noise.x=shot;c.optics.noise.y=variance;
    c.geometry.w=wideStill ? 0x80000000u : 0u;
    c.optics.noise.w=mode>=3 ? 1.f : 0.f;
    if(profile) {
        for(int k=0;k<3;k++){
            c.transform.a[k]=profile[3*k]; c.transform.b[k]=profile[3*k+1]; c.transform.c[k]=profile[3*k+2];
        }
        c.optics.noise.w=profile[9];
    }
    if(mode>=3)mode-=2;
    float2 noise={shot,variance};
    for(int y=0;y<height;y+=16)for(int x=0;x<width;x+=16){
        float t[676],green[676];
        for(int j=0;j<676;j++){
            int xx=std::abs(x+j%26-5),yy=std::abs(y+j/26-5);
            xx=width-1-std::abs(width-1-xx);yy=height-1-std::abs(height-1-yy);
            t[j]=src[yy*width+xx];
        }
        float2 rows[416];
        if(mode==2)for(int j=0;j<416;j++)rows[j]=chromaRow(t,(j/16)*26+j%16+5);
        for(int j=0;j<324;j++){
            int i=(4+j/18)*26+4+j%18;
            int shift=profile ? -1 : 0; // origin = group - 5, q = lane + 4
            uint ch=bayer::channel(int2{j%18+shift,j/18+shift},red);
            float v=mode>0?greenVariance(t,i,c.gains[ch],noise):max(1e-12f,variance+shot*max(0.f,t[i]));
            float shadow=mode==0?0.f:(1.f-iso)*shadowMatch(t,i,red,noise,limit);
            float match=red==3 && limit<.0075f && t[i]<c.limits.x*c.gains[ch] ? (profile ? profile[18] : 0.f) : 0.f;
            green[i]=ch==1u?measuredGreen(t,i,max(shadow,c.optics.noise.w),noise,limit,match):(mode==0?legacyGreenAt(t,i,iso,v):(red==3?wideGreen(t,i,iso,v,shadow,limit,noise,match):greenAt(t,i,iso,v)));
            if(mode>0) green[i]=phaseGreen(t,i,ch,green[i],c,noise,widePhaseWeight(c));
        }
        for(int py=0;py<16;py++)for(int px=0;px<16;px++){
            int i=(py+5)*26+px+5;
            uint site=bayer::site(int2{px,py})^red;
            float eps=max(1e-6f,sqrt(variance+shot*max(0.f,green[i])));
            // RGB
            if(mode==2)out=cleanChroma(t,rows+(py+5)*16+px,i,site,out,c,noise);
            for(int k=0;k<3;k++)dest[3*((y+py)*width+x+px)+k]=out[k];
        }
    }
}
API void develop(float *src,float *dest,int width,int height,uint red,float iso,float variance,
                 float shot,float r,float b,float limit,int mode,const float *profile){
    developForLens(src,dest,width,height,red,iso,variance,shot,r,b,limit,mode,profile,true);
}
API void process(float *src,float *dest,int width,int height,uint red,float iso,float variance,
                 float shot,float r,float b,float limit,int mode){
    develop(src,dest,width,height,red,iso,variance,shot,r,b,limit,mode,nullptr);
}
API void wideTrace(const float *rgb,float *out,int w,int h,const float *profile,float shot,float variance,uint look){
    float3x3 transform{};
    OpticalParams o{};
    for(int k=0;k<3;k++){
        transform.a[k]=profile[3*k]; transform.b[k]=profile[3*k+1]; transform.c[k]=profile[3*k+2];
    }
    for(int k=0;k<4;k++) o.radial[k]=profile[10+k];
    o.vignette.x=profile[14];o.tangent.w=profile[17];
    const float cx=w*profile[15],cy=h*profile[16];
    const float radius=std::hypot(max(cx,w-cx),max(cy,h-cy));
    const float scale=dot(transform*v3(1.f),bayer::p3Luma)/.83354f;
    for(int y=0;y<h;y++)for(int x=0;x<w;x++){
        int i=y*w+x;
        float3 v={rgb[3*i],rgb[3*i+1],rgb[3*i+2]};
        float dx=(x+.5f-cx)/radius, dy=(y+.5f-cy)/radius;
        float3 lens=v*bayer::falloff(min(1.f,dx*dx+dy*dy),o);
        float3 a=(transform*lens)/.83354f;
        float3 display=bayer::tone(a,look,float2(shot*scale,variance*scale*scale));
        float3 master{};
        for(int k=0;k<3;k++){
            float z=display[k];
            float code=z<=.0031308f?12.92f*z:1.055f*pow(z,1.f/2.4f)-.055f;
            master[k]=std::round(saturate(code)*65535.f)/65535.f;
        }
        out[4*i]=dot(lens,bayer::p3Luma);
        out[4*i+1]=dot(a,bayer::p3Luma);
        out[4*i+2]=dot(display,bayer::p3Luma);
        out[4*i+3]=dot(master,bayer::p3Luma);
    }
}
API void mosaic(float *src,float *dest,int width,int height,uint red,float iso,float variance){
    process(src,dest,width,height,red,iso,variance,0,1,1,.0069f,1);
}
API void reconstructCFA(uint16_t *src,float *out,int w,int h,float r,float b,uint red){
    Mosaic m{src,w,h};
    Calibration c{};
    c.gains={r,1,b,.25f};c.geometry.z=red;
    c.black=(float4)528.f;c.reciprocalRange=(float4)(1.f/3567);
    c.limits={red?.78353f:.82453f,red?.83354f:.87716f,0,0};
    for(int y=0;y<h;y++)for(int x=0;x<w;x++){
        int2 p={x,y};
        float v=codeAtSite(m,p,c);
        out[y*w+x]=inpaint(m,p,v,c)*c.gains[bayer::channel(p,red)];
    }
}
API void reconstruct(uint16_t *src,float *out,int w,int h,float r,float b){
    reconstructCFA(src,out,w,h,r,b,3);
}
API float opposedMean(float a,float b){return bayer::opposed(a,b);}
