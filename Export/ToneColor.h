#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>

static inline uint32_t LRBig32(const uint8_t *p) {
    return ((uint32_t)p[0]<<24) | ((uint32_t)p[1]<<16) | ((uint32_t)p[2]<<8) | p[3];
}

// Essential tmap colr payload. ICC v4 LUT profiles need not carry rXYZ/TRC.
// Verify the numeric CICP tag, never match a localized profile name.
static inline bool LRToneColor(const uint8_t *p, size_t n) {
    static const uint8_t pq[] = {'n','c','l','x',0,12,0,16,0,6,128};
    if (n == sizeof pq) return !memcmp(p,pq,n);
    if (n < 136 || memcmp(p,"prof",4)) return false;
    p += 4;
    n -= 4;
    if (n>16777216 || LRBig32(p)!=n || p[8]!=4 || memcmp(p+12,"mntrRGB XYZ ",12) ||
        memcmp(p+36,"acsp",4)) return false;
    uint32_t count=LRBig32(p+128);
    if (!count || count>256 || count>(n-132)/12) return false;
    bool cicp=false, white=false, transform=false;
    for (uint32_t i=0;i<count;i++) {
        const uint8_t *t=p+132+12*i;
        uint32_t off=LRBig32(t+4), len=LRBig32(t+8);
        if ((off&3) || off<132+12*count || off>n || len<8 || len>n-off) return false;
        for (uint32_t j=0;j<i;j++) {
            const uint8_t *prev=p+132+12*j;
            uint32_t a=LRBig32(prev+4), b=LRBig32(prev+8);
            if (!memcmp(prev,t,4) || ((a!=off || b!=len) && a<off+len && off<a+b)) return false;
        }
        const uint8_t *v=p+off;
        if (!memcmp(t,"cicp",4)) {
            static const uint8_t rgb[]={'c','i','c','p',0,0,0,0,12,16,0,1};
            cicp=len==sizeof rgb && !memcmp(v,rgb,len);
        } else if (!memcmp(t,"wtpt",4)) {
            uint32_t x=len==20 ? LRBig32(v+8) : 0;
            uint32_t z=len==20 ? LRBig32(v+16) : 0;
            white=len==20 && !memcmp(v,"XYZ ",4) && LRBig32(v+4)==0 &&
                  x>=63170 && x<=63210 && LRBig32(v+12)==65536 && z>=54030 && z<=54090;
        } else if (!memcmp(t,"A2B0",4)) {
            if (len<32 || memcmp(v,"mAB ",4) || v[8]!=3 || v[9]!=3) return false;
            for (int k=12;k<=28;k+=4) {
                uint32_t pos=LRBig32(v+k);
                if (!pos && k!=12) continue;
                if ((pos&3) || pos<32 || pos>len-12) return false;
                if (k==16) {
                    if (len-pos<48) return false;
                } else if (k==24) {
                    if (len-pos<20) return false;
                    const uint8_t *grid=v+pos;
                    if (grid[0]<2 || grid[1]<2 || grid[2]<2 || (grid[16]!=1 && grid[16]!=2)) return false;
                    if (3u*grid[0]*grid[1]*grid[2]*grid[16]>len-pos-20) return false;
                } else {
                    for (int c=0;c<3;c++) {
                        if (pos>len-12) return false;
                        const uint8_t *curve=v+pos;
                        if (LRBig32(curve+4)!=0) return false;
                        uint32_t bytes;
                        if (!memcmp(curve,"curv",4)) {
                            uint32_t samples=LRBig32(curve+8);
                            if (samples>(len-pos-12)/2) return false;
                            bytes=12+2*samples;
                        } else if (!memcmp(curve,"para",4)) {
                            static const uint8_t params[]={1,3,4,5,7};
                            if (curve[8] || curve[9]>4) return false;
                            bytes=12+4*params[curve[9]];
                        } else return false;
                        if (bytes>len-pos) return false;
                        pos+=(bytes+3)&~3u;
                    }
                }
            }
            transform=true;
        }
    }
    return cicp && white && transform;
}
