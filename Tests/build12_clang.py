"""Run with python Tests/build12_clang.py [path-to-clang]. Host arithmetic, not an MSL compiler."""
from pathlib import Path
import re
import subprocess
import sys
import os
import tempfile

ROOT = Path(__file__).resolve().parents[1]
metal = (ROOT/'Metal/LongExpShaders.metal').read_text(encoding='utf8')


def section(start, end):
    i = metal.index(start)
    return metal[i:metal.index(end,i)]


# Clang ext_vector_type has Metal-like swizzles but C++ constructor syntax.
# Stub the pixel source with linear test data. Use the actual kernels for
# every state update, including texture indexing, gating and decay.
blend = section('inline float3 opticalSkirt', 'inline float median9')
# Retired scalar dispatch wrappers remain solely as the host oracle.
blend += r"""// Single-frame linear P3 entry points retain the Phase 2 bindings.
kernel void longexp_light_trails_step(FRead frameIn [[texture(0)]], FRW bgMean [[texture(1)]],
    FRW bgStats [[texture(2)]], FRW trailSum [[texture(3)]], FRW trailMeta [[texture(4)]],
    constant LRLightTrailParams& p [[buffer(0)]], constant float* rowH [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    (void)rowH;
    uint2 evenSite=uint2(2u*gid.x,gid.y), oddSite=evenSite+uint2(1,0);
    float3 bg=p.frameIndex ? bgMean.read(gid).rgb : float3(0);
    float2 stats=p.frameIndex ? float2(bgStats.read(evenSite).r,bgStats.read(oddSite).r) : float2(0);
    float4 t(0);
    float2 meta(0);
    bool loaded=p.frameIndex==0, changed=loaded;
    float tau=p.tauTrailAbs;
    trailObservation(frameIn.read(gid),frameIn,frameIn,gid,nullptr,nullptr,nullptr,false,
                     p,trailSum,trailMeta,bg,stats,t,meta,loaded,changed,tau);
    bgMean.write(float4(bg,tau),gid);
    bgStats.write(float4(stats.x),evenSite);
    bgStats.write(float4(stats.y),oddSite);
    if (changed) {
        trailSum.write(t,gid);
        trailMeta.write(float4(meta.x),evenSite);
        trailMeta.write(float4(meta.y),oddSite);
    }
}

kernel void longexp_motion_smooth_step(FRead frameIn [[texture(0)]], FRW meanTex [[texture(1)]],
    FRW varMeta [[texture(2)]], device LRP2State* p2Half [[buffer(0)]],
    constant LRMotionSmoothParams& p [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    (void)p2Half;
    float4 mu=p.frameIndex ? meanTex.read(gid) : float4(0);
    float4 s=p.frameIndex ? varMeta.read(gid) : float4(0);
    smoothObservation(frameIn.read(gid),mu,s,p);
    meanTex.write(mu,gid);
    varMeta.write(s,gid);
}

"""
def translate_blend(blend):
    blend = re.sub(r'\[\[.*?\]\]', '', blend)
    blend = blend.replace('int2(g)', '__builtin_convertvector(g,int2)')
    blend = re.sub(r'int2\(([-\d]+),([-\d]+)\)', r'int2{\1,\2}', blend)
    for kind, name in [('float3','total'), ('float4','streak'), ('float4','t'), ('float2','meta')]:
        blend = blend.replace(f'{kind} {name}(', f'{kind} {name}={kind}(')
    return blend


blend = translate_blend(blend)
source = r"""
#include <algorithm>
#include <array>
#include <cassert>
#include <cmath>
#include "Docs/Codex/SharedABI/LumenRawABI.h"
using std::array;
using std::max;
using std::min;
using std::abs;
using std::exp;
using std::log;
using std::sqrt;
using std::isfinite;
using uint = unsigned;
using float2 = float __attribute__((ext_vector_type(2)));
using float3 = float __attribute__((ext_vector_type(3)));
using float4 = float __attribute__((ext_vector_type(4)));
using int2 = int __attribute__((ext_vector_type(2)));
using uint2 = uint __attribute__((ext_vector_type(2)));
float dot(float3 a,float3 b){return a.x*b.x+a.y*b.y+a.z*b.z;}
float saturate(float x){return std::clamp(x,0.f,1.f);}
uint2 clampU2(int2,uint2){return {0,0};}
float2 make2(float a,float b){return {a,b};}
float2 make2(float v){return (float2)v;}
float4 make4(float3 a,float b){return {a.x,a.y,a.z,b};}
float4 make4(float v){return (float4)v;}
struct Tex {
    float4 *p;
    uint get_width(){return 1;}
    uint get_height(){return 1;}
    float4 read(uint2 g){return p[g.x];}
    void write(float4 v,uint2 g){p[g.x]=v;}
};
using FRead=Tex;
using FRW=Tex;
struct WarpState {bool drop;};
float4 videoPixel(Tex y,Tex,uint2 g,const LRLinearizeParams&,const float*,const WarpState& w,bool a){
    return a&&w.drop ? (float4)0.f : y.read(g);
}
float2 batchCenter(uint2 g,Tex y,uint mask){
    return mask ? ((__builtin_convertvector(g,float2)+.5f)/make2(float(y.get_width()),float(y.get_height())))*2-1 : (float2)0.f;
}
float4 batchPixel(Tex y,Tex uv,uint2 g,const LRLinearizeParams& p,const float* rows,const WarpState& w,bool a,float2){
    return videoPixel(y,uv,g,p,rows,w,a);
}
#define thread
#define device
#define kernel
#define constant const
constexpr bool lrVideoFast=false;
#define float2(...) make2(__VA_ARGS__)
#define float3(...) (float3)(__VA_ARGS__)
#define float4(...) make4(__VA_ARGS__)
#define uint2(a,b) uint2{a,b}
""" + section('constant float3 p3Y', 'kernel void linearize_raw_bayer').replace(
    'float3(0.2289746f,0.6917385f,0.0792869f)', '{0.2289746f,0.6917385f,0.0792869f}') + blend + r"""
// A scalar ID represents each candidate matrix in the rollback logic.
struct Fit { float correction,best,error; };
struct Params { uint z; };
void step(Fit &state,float *scratch,Params params) {
""" + section('    // correction is a trial','    float3x3 inc(') + r"""
    state.correction+=rhs[0];
}
""" + section('inline uint registrationDrop', '// Measure robust normal-flow') + r"""
int main() {
    assert(registrationDrop(3481,0,0,.5f)==3u);
    assert(registrationDrop(3482,0,0,.5f)==0u);
    assert(registrationDrop(4096,0,1.f,7.f)==0u);
    assert(registrationDrop(4096,0,1.01f,7.f)==1u);
    assert(registrationDrop(4096,0,1.51f,.5f)==2u);
    assert(registrationDrop(4096,0,-1.f,-1.f)==0u);
    assert(registrationDrop(4096,NAN,0,0)==2u);
    float scratch[46]={};
    scratch[45]=256;
    scratch[44]=256;
    for (int i: {0,8,15,21,26,30,33,35}) scratch[i]=1.e10f;
    scratch[36]=1.e10f;
    Fit state={0,0,0};
    step(state,scratch,{0});
    assert(state.correction==1.f);
    scratch[44]=128;
    step(state,scratch,{1});
    assert(state.correction==2.f);
    scratch[44]=129;
    step(state,scratch,{2});
    assert(state.correction==1.f && state.error==.5f);
    for (float bad:{0.f,-1.f,NAN,INFINITY,1.e-12f}) {
        scratch[26]=bad;
        state.correction=3.f;
        step(state,scratch,{0});
        assert(state.correction==3.f);
    }
    static float rows[6*3024*9]={};
    for(uint mode=0;mode<4;mode++){
        float4 fused[12]={},ref[12]={};
        LRLightTrailParams a={};
        a.nBgCap=mode==3 ? 1 : 1800;
        a.tauBgAbs=.025f; a.kBg=3.5f; a.kDark=4.5f; a.kTrail=5.f; a.beta=12.f;
        a.sigmaFloor=.004f; a.warmupFrames=15; a.tauTrailAbs=.04f;
        a.decayGamma=(mode&1) ? .96f : 1.f; a.cGuard=.92f;
        LRMotionSmoothParams b={};
        b.tukeyC=4.685f; b.motionScale=1; b.readNoiseB=.000016f; b.huberK=1.345f;
        b.warmupFrames=12; b.rejectRunLimit=60; b.estimator=mode>>1;
        LRLinearizeParams color[6]={};
        uint2 at={0,0};
        if(mode==0) {
            for(int x=-1;x<15;x++) {
                float4 pixel[8]={};
                float previous=0.f;
                for(int k=0;k<60;k++) {
                    // A stationary lamp and 15 sites crossed by the orb,
                    // including those occupied in the first exposure.
                    float value=x<0 || (k%24>=x && k%24<x+3) ? .9f : .025f;
                    float4 light={value,value,value,1};
                    a.frameIndex=k;
                    longexp_light_trails_step({&light},{pixel},{pixel+2},{pixel+4},{pixel+6},a,nullptr,at);
                    float peakY=pixel[7].x;
                    float displayY=max(pixel[0].x,peakY);
                    assert(displayY+1e-6f>=previous);
                    assert(pixel[0].w<=.040001f && pixel[3].x<1e-6f);
                    if(k>=x) assert(displayY>.89999f);
                    if(x<0) assert(peakY==0.f && pixel[4].w==0.f);
                    previous=displayY;
                }
            }
        }
        for(uint start=0;start<93;){
            uint n=start<90 ? 6 : (start==90 ? 2 : 1);
            float4 v[6]={};
            WarpState w[6]={};
            array<Tex,6> tex{};
            for(uint i=0;i<n;i++){
                uint k=start+i;
                float z=(k>=15 && k%7==0) ? .96f : .05f+.001f*(k%4);
                v[i]={z,z*.7f,z*.9f,1};
                tex[i]={&v[i]};
                w[i].drop=k==26;
                float4 frame=w[i].drop ? (float4)0.f : v[i];
                a.frameIndex=k;
                b.frameIndex=k;
                longexp_light_trails_step({&frame},{ref},{ref+2},{ref+4},{ref+6},a,nullptr,at);
                longexp_motion_smooth_step({&frame},{ref+8},{ref+10},nullptr,b,at);
            }
            a.frameIndex=start;
            b.frameIndex=start;
            uint2 batch={n,63};
            video_trails_batch({fused},{fused+2},{fused+4},{fused+6},tex,tex,a,color,rows,w,batch,at);
            video_smooth_batch({fused+8},{fused+10},tex,tex,b,color,rows,w,batch,at);
            for(int j=0;j<12;j++) for(int c=0;c<4;c++) assert(abs(fused[j][c]-ref[j][c])<1e-6f);
            start+=n;
        }
        assert(fused[8].w==92 && fused[4].w>0);
    }
}
"""


def run():
    clang = sys.argv[1] if len(sys.argv)>1 else 'clang'
    with tempfile.TemporaryDirectory() as work:
        directory = Path(work)
        cpp = directory/'shader.cpp'
        cpp.write_text(source, encoding='utf8')
        for name, inputs in [('abi',['-std=c11','Tests/ABI.c','Processing/CheckpointCRC.c']),
                             ('shader',['-std=c++17',str(cpp)])]:
            binary = directory/(name+'.exe')
            cc = [os.environ['ZIG'],'cc' if name=='abi' else 'c++'] if 'ZIG' in os.environ else [clang]
            subprocess.run(cc+['-ffp-contract=off','-I.','-Wall','-Wextra','-Werror','-fno-fast-math',
                            *inputs,'-o',str(binary)],cwd=ROOT,check=True)
            subprocess.run([str(binary)],check=True)
            print('PASS strict Clang',name)


if __name__ == '__main__':
    run()
