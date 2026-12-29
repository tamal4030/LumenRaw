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
