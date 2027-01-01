#ifdef NDEBUG
#error Assertions required
#endif
// Strict Clang translation of sharedY and sharedUV. Run all 32 preloads
// before the shuffle phase. Check both channels and the exact scalar mix order.
#include <cassert>
#include <initializer_list>
#include <cstdint>
#include <cstdio>
#include <cstring>
using uint=unsigned;
using ushort=unsigned short;
using float2=float __attribute__((ext_vector_type(2)));
using uint2=uint __attribute__((ext_vector_type(2)));
uint2 min(uint2 a,uint2 b){return __builtin_elementwise_min(a,b);}
template<class T> T mix(T a,T b,float t){return a+(b-a)*t;}
float2 lanes[32];
uint reads=0;
float2 simd_shuffle(float2,ushort i){assert(i<32);return lanes[i];}
struct FRead {
    uint salt;
    uint get_width() const { return 4032; }
    uint get_height() const { return 3024; }
    float2 read(uint2 p) const {
        ++reads;
        uint v=(p.x*1738763u+p.y*2100391u+salt)*104729u;
        return {float(v&255)/255.f,float((v>>8)&255)/255.f};
    }
};
#define uint2(a,b) (uint2{uint(a),uint(b)})
#define float2(a,b) (float2{a,b})
// EXTRACT
#undef uint2
#undef float2
static uint seed=0;
static uint randomWord(){return seed=seed*1664525+1013904223;}
static float frac(){return (randomWord()>>8)/16777216.f;}
int main(){
    uint tests=0;
    for(uint y=0;y<3024;++y) for(uint x=0;x<4032;++x) {
        float2 old=((float2{float(x),float(y)}+.5f)/float2{4032,3024})*2-1;
        float2 value=batchCenter(uint2{x,y},FRead{0},63);
        assert(!memcmp(&value,&old,sizeof(old)));
    }
    puts("PASS 12192768 shared centered coordinates, exactly equal to per-observation normalization");
    for(uint i=0;i<5000;++i){
        FRead tex{randomWord()};
        for(bool luma:{true,false}){
            uint2 last=luma?uint2{4031,3023}:uint2{2015,1511};
            uint2 origin={randomWord()%(last.x+1),randomWord()%(last.y+1)};
            if(i%5==0) origin=last-uint2{i%9,i%5};
            if(i%7==0) origin=uint2{0,0};
            reads=0;
            for(uint lane=0;lane<32;++lane){
                if(luma) sharedY(tex,lane,origin,last,uint2{0,0},float2{0,0});
                else sharedUV(tex,lane,origin,last,uint2{0,0},float2{0,0});
            }
            assert(reads==(luma?64u:32u));
            for(uint lane=0;lane<32;++lane){
                uint2 rel={randomWord()%(luma?9u:5u),randomWord()%(luma?5u:4u)};
                uint2 a=min(origin+rel,last),b=min(a+1u,last);
                float2 f={a.x==last.x?0.f:frac(),a.y==last.y?0.f:frac()};
                float2 ref=mix(mix(tex.read(a),tex.read({b.x,a.y}),f.x),
                               mix(tex.read({a.x,b.y}),tex.read(b),f.x),f.y);
                if(luma){
                    float value=sharedY(tex,lane,origin,last,a-origin,f);
                    assert(!memcmp(&value,&ref,sizeof(float)));
                }else{
                    ref*=255.f;
                    float2 value=sharedUV(tex,lane,origin,last,a-origin,f);
                    assert(!memcmp(&value,&ref,sizeof(ref)));
                }
                ++tests;
            }
        }
    }
    printf("PASS %u exact gather comparisons. SIMD32 420f Y+UV loads aligned 256->96, tripod 160->64\n",tests);
}
