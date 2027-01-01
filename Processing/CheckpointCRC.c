#include "CheckpointCRC.h"
#if defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#include <string.h>
#endif

uint32_t LRCRC32C(uint32_t seed, const void *bytes, size_t length) {
    const uint8_t *p = bytes;
    uint32_t crc = ~seed;
#if defined(__ARM_FEATURE_CRC32)
    while (length >= 8) {
        uint64_t word;
        memcpy(&word, p, sizeof(word));
        crc = __crc32cd(crc, word);
        p += 8;
        length -= 8;
    }
    while (length--) crc = __crc32cb(crc, *p++);
#else
    while (length--) {
        crc ^= *p++;
        for (int bit = 0; bit < 8; ++bit)
            crc = (crc >> 1) ^ (0x82f63b78u & (0u - (crc & 1u)));
    }
#endif
    return ~crc;
}

#include <string.h>

// Store the constant upper bytes of a run of 32 neighboring samples once.
// Work on the bit patterns, including subnormals, signed zero and NaN payloads.
// On-disk words are little endian on both Apple arm64 and the Windows host.
size_t LRPackChunk(const void *rgba, size_t pixels, void *packed, size_t capacity) {
    if (!pixels || pixels > 16384 || !rgba || !packed ||
        capacity < 5 + 16*pixels + 4*((pixels+31)/32)) return 0;
    const uint8_t *src = rgba;
    uint8_t *out = packed;
    unsigned planes = 3;
    for (size_t i=0;i<pixels;++i) {
        uint32_t alpha;
        memcpy(&alpha,src+16*i+12,4);
        if (alpha != 0x3f800000u) { planes=4; break; }
    }
    out[4]=(uint8_t)planes;
    size_t pos=5;
    for (size_t base=0;base<pixels;base+=32) {
        size_t n=pixels-base<32 ? pixels-base : 32;
        for (unsigned c=0;c<planes;++c) {
            const uint8_t *p=src+base*16+c*4;
            uint32_t first,changed=0;
            memcpy(&first,p,4);
            for (size_t j=1;j<n;++j) {
                uint32_t word;
                memcpy(&word,p+16*j,4);
                changed |= word^first;
            }
            unsigned width=0;
            while (changed) { ++width; changed>>=8; }
            out[pos++]=(uint8_t)width;
            memcpy(out+pos,p+width,4-width);
            pos+=4-width;
            for (size_t j=0;j<n;++j) {
                memcpy(out+pos,p+j*16,width);
                pos+=width;
            }
        }
    }
    // No entropy gain: fall back to a contiguous, lossless RGB(A) chunk.
    if (pos >= 5+pixels*planes*4) {
        out[4]|=0x80;
        pos=5;
        for (size_t j=0;j<pixels;++j) {
            memcpy(out+pos,src+j*16,planes*4);
            pos+=planes*4;
        }
    }
    uint32_t length=(uint32_t)pos;
    memcpy(out,&length,4);
    return pos;
}

int LRUnpackChunk(const void *packed, size_t bytes, void *rgba, size_t pixels) {
    if (!pixels || pixels>16384 || !packed || !rgba || bytes<5 || bytes>5+16*pixels) return 0;
    const uint8_t *in=packed;
    uint8_t *dst=rgba;
    uint32_t length;
    memcpy(&length,in,4);
    unsigned planes=in[4]&127;
    if (length!=bytes || (planes!=3 && planes!=4)) return 0;
    size_t pos=5;
    if (in[4]&128) {
        if (bytes!=5+pixels*planes*4) return 0;
        for (size_t j=0;j<pixels;++j) {
            memcpy(dst+j*16,in+pos,planes*4);
            pos+=planes*4;
        }
    } else {
        for (size_t base=0;base<pixels;base+=32) {
            size_t n=pixels-base<32 ? pixels-base : 32;
            for (unsigned c=0;c<planes;++c) {
                if (pos>=bytes) return 0;
                unsigned width=in[pos++];
                if (width>4 || bytes-pos<4-width+n*width) return 0;
                const uint8_t *shared=in+pos;
                pos+=4-width;
                for (size_t j=0;j<n;++j) {
                    uint8_t *p=dst+(base+j)*16+c*4;
                    memcpy(p,in+pos,width);
                    memcpy(p+width,shared,4-width);
                    pos+=width;
                }
            }
        }
    }
    if (pos!=bytes) return 0;
    if (planes==3) {
        const uint32_t one=0x3f800000u;
        for (size_t j=0;j<pixels;++j) memcpy(dst+16*j+12,&one,4);
    }
    return 1;
}
