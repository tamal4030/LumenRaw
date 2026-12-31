#include "Host.h"
#include <assert.h>
#include <string.h>
_Static_assert(LR_APP_PEAK_RAM_CAP_BYTES == 1450ULL*1024*1024, "peak RAM");
_Static_assert(LR_VIDEO_BATCH_SIZE == 6, "video batch");
_Static_assert(offsetof(LRLinearizeParams, cometDecay) == 72, "sensor-time decay");
_Static_assert(sizeof(LRLLFParams) == 32, "LLF ABI");
_Static_assert(sizeof(LRGainMapSynthParams) == 48, "gain map ABI");
_Static_assert(sizeof(LRMFSRGatherUniforms) == 128, "gather ABI");
_Static_assert(_Alignof(LrawGyroSample) == 8, "gyro alignment");
_Static_assert(_Alignof(LrawCheckpointHeader) == 8, "header alignment");
_Static_assert(_Alignof(LRLinearizeParams) == 4, "scalar alignment");
_Static_assert(offsetof(LRLinearizeParams, transferID) == 44, "transfer");
_Static_assert(offsetof(LRLightTrailParams, decayGamma) == 44, "comet decay");
_Static_assert(offsetof(LRMotionSmoothParams, rejectRunLimit) == 44, "reject");
_Static_assert(offsetof(LRBulbParams, warpInv) == 48, "warp");
int main(void) {
    const char text[] = "123456789";
    const uint32_t crc = LRCRC32C(0, text, 9);
    assert(crc == 0xe3069283u);
    assert(LRCRC32C(LRCRC32C(0, text, 4), text + 4, 5) == crc);
    LrawCheckpointHeader h = {0};
    h.magicLo = LR_CKPT_MAGIC_LO;
    h.magicHi = LR_CKPT_MAGIC_HI;
    h.version = 1;
    h.payloadCRC32C = crc;
    h.headerCRC32C = LRCRC32C(0, (const uint8_t *)&h + 16, 112);
    assert(memcmp(&h, "LRAWCHK1", 8) == 0);
    LrawCheckpointHeader copy;
    memcpy(&copy, &h, sizeof(h));
    assert(copy.headerCRC32C == LRCRC32C(0, (const uint8_t *)&copy + 16, 112));
    copy.payloadCRC32C ^= 1;
    assert(copy.headerCRC32C != LRCRC32C(0, (const uint8_t *)&copy + 16, 112));
    return 0;
}
