#ifdef NDEBUG
#error Assertions required
#endif
#include "../Processing/CheckpointCRC.h"
#include "../Diagnostics/ReadoutEdge.h"
#include <assert.h>
#include <time.h>
#include <stdio.h>
#include <string.h>

static uint32_t rng=17;
static uint32_t nextWord(void) {
    rng=1664525u*rng+1013904223u;
    return rng;
}
static void checkpoint(int kind, size_t total) {
    static uint32_t raw[16384*4], restored[16384*4];
    static uint8_t blob[264197];
    uint32_t before=0, after=0;
    size_t bytes=0;
    clock_t encode=0;
    for (size_t base=0;base<total;base+=16384) {
        size_t n=total-base<16384 ? total-base : 16384;
        for (size_t i=0;i<n;++i) {
            for (unsigned c=0;c<4;c++) {
                uint32_t word=nextWord();
                if (kind==0) {
                    float x=(float)((i+base)%4032)/4032.f + (float)(word%4096)/4194304.f;
                    x*=(c+1)*0.25f;
                    memcpy(&word,&x,4);
                }
                if (kind<2 && c==3) word=0x3f800000u;
                if (kind==3) word=0x80000000u;
                raw[4*i+c]=word;
            }
        }
        clock_t start=clock();
        size_t k=LRPackChunk(raw,n,blob,sizeof blob);
        encode+=clock()-start;
        assert(k && k<=5+16*n && !LRPackChunk(raw,n,blob,4));
        bytes+=k;
        assert(!LRUnpackChunk(blob,k-1,restored,n));
        assert(LRUnpackChunk(blob,k,restored,n));
        assert(!memcmp(raw,restored,16*n));
        before=LRCRC32C(before,raw,16*n);
        after=LRCRC32C(after,restored,16*n);
        if (!base) {
            blob[k-1]^=1;
            assert(!LRUnpackChunk(blob,k,restored,n) ||
                   LRCRC32C(0,restored,16*n)!=before);
            blob[4]=0xff;
            assert(!LRUnpackChunk(blob,k,restored,n));
        }
    }
    assert(before==after);
    if (kind==0) assert(bytes<total*10);
    if (kind==1) assert(bytes<=12*total+5*((total+16383)/16384));
    printf("Checkpoint %d: %zu -> %zu bytes, CRC32C=%08x, encode %.1f ms\n",
           kind,16*total,bytes,before,1000.*encode/CLOCKS_PER_SEC);
}
static void track(int ten,int sign) {
    uint8_t plane[5][2048]={0};
    double last=300, velocity=0;
    for (int i=0;i<100;i++) {
        int at=300+4*(i<50?i:100-i);
        for (int row=0;row<5;row++) for (int x=0;x<1024;x++) {
            int t=x-at+6;
            int v=100+sign*(t<0?0:t>12?18:t*3/2);
            if (i && x>625) v+=sign*70;
            plane[row][x*(1+ten)+ten]=(uint8_t)v;
        }
        double near=LRTrackPrediction(last,velocity,1./30,1024);
        LREdge edge=LRFindEdge(*plane,2048,1024,ten,near,i?216:1024,i?sign:0,i?35:45);
        assert(edge.sign==sign && fabs(edge.x-at)<1 && edge.peak<80);
        velocity=(edge.x-last)*30;
        last=edge.x;
    }
    memset(plane,0,sizeof plane);
    assert(!LRFindEdge(*plane,2048,1024,ten,last,1024,0,35).sign);
    memset(plane[2]+1024,255,1024);
    assert(!LRFindEdge(*plane,2048,1024,ten,last,1024,0,35).sign);
}
// File envelope oracle for ordered slots. Exercise the production CRC and codec.
typedef struct {
    uint32_t version, frames, checksum, codec, stored, headerCRC;
    uint8_t data[640];
} Slot;
static int restore(const Slot *s, size_t length, uint32_t *dst) {
    if (s->stored!=length || length>sizeof s->data ||
        LRCRC32C(0,s,offsetof(Slot,headerCRC))!=s->headerCRC) return 0;
    if (s->version==1 && s->codec==0 && length==512) memcpy(dst,s->data,512);
    else if (s->version!=2 || s->codec!=1 || !LRUnpackChunk(s->data,length,dst,32)) return 0;
    return LRCRC32C(0,dst,512)==s->checksum ? (int)s->frames : 0;
}
static void recovery(void) {
    uint32_t src[128], dst[128];
    for(int i=0;i<128;++i) src[i]=i%4==3?0x3f800000u:nextWord();
    Slot old={.version=1,.frames=120,.stored=512}, next={.version=2,.frames=150,.codec=1};
    memcpy(old.data,src,512);
    old.checksum=LRCRC32C(0,src,512);
    old.headerCRC=LRCRC32C(0,&old,offsetof(Slot,headerCRC));
    src[1]=0x80000000u; src[6]=0x7fc01234u;
    next.checksum=LRCRC32C(0,src,512);
    size_t n=LRPackChunk(src,32,next.data,sizeof next.data);
    next.stored=(uint32_t)n;
    next.headerCRC=LRCRC32C(0,&next,offsetof(Slot,headerCRC));
    assert(restore(&old,512,dst)==120);
    assert(restore(&next,n,dst)==150 && !memcmp(src,dst,512));
    assert(!restore(&next,n-1,dst) && !restore(&next,n+1,dst));
    next.codec^=1; assert(!restore(&next,n,dst)); next.codec^=1;
    next.data[n-1]^=1;
    int frames=restore(&next,n,dst);
    if (!frames) frames=restore(&old,512,dst);
    assert(frames==120 && !memcmp(old.data,dst,512));
    puts("PASS simulated manifest 120/150, legacy, torn length, header and newest-slot CRC fallback");
}
int main(void) {
    recovery();
    rng=17;
    checkpoint(0,4032*3024);
    checkpoint(1,4032*3024);
    checkpoint(2,16385);
    checkpoint(3,33);
    for (int ten=0;ten<=1;ten++) for(int s=-1;s<=1;s+=2) track(ten,s);
    puts("PASS 400 soft edge frames, competing bezel, reversals, blank and isolated rows");
    return 0;
}
