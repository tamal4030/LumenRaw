/*
 * LumenRawABI.h — Shared C / Swift 6 / Metal 3.x Binary ABI Header
 * Target: iPhone 15 Plus (iPhone15,5), A16 Bionic (G15P / Apple8), iOS 27.3
 *
 * Rules:
 *  - ZERO `float3` / `simd_float3` / `simd_quatd` fields inside cross-language structs
 *    (avoids 12-byte vs 16-byte implicit padding mismatches across Swift / C / MSL).
 *  - All structs use explicit scalar fields and explicit tail padding (`_pad*`).
 *  - Little-endian ARM64 / Apple8 GPU memory layout.
 *  - Validate in Swift at startup with `precondition(MemoryLayout<T>.stride == ...)`.
 *  - Include as Xcode Swift bridging header AND `#include "LumenRawABI.h"` in MSL.
 */

#ifndef LUMENRAW_ABI_H
#define LUMENRAW_ABI_H

#ifdef __METAL_VERSION__
    #include <metal_stdlib>
    using namespace metal;
    typedef uchar  lr_u8;
    typedef ushort lr_u16;
    typedef uint   lr_u32;
    typedef ulong  lr_u64;
    typedef int    lr_i32;
    typedef float    lr_f32;
    /* MSL does not expose double in kernel/constant buffers. */
    #define LR_STATIC_ASSERT(cond, msg) static_assert(cond, msg)
#else
    #include <stdint.h>
    #include <stddef.h>
    typedef uint8_t  lr_u8;
    typedef uint16_t lr_u16;
    typedef uint32_t lr_u32;
    typedef uint64_t lr_u64;
    typedef int32_t  lr_i32;
    typedef float    lr_f32;
    typedef double   lr_f64;
    #if defined(__cplusplus)
        #define LR_STATIC_ASSERT(cond, msg) static_assert(cond, msg)
    #else
        #define LR_STATIC_ASSERT(cond, msg) _Static_assert(cond, msg)
    #endif
#endif

/* =========================================================================
 * 1. Canonical Hardware, Pipeline & Binary Format Constants
 * ========================================================================= */

#define LR_APP_PEAK_RAM_CAP_BYTES      1520435200ULL /* 1,450 MiB hard cap */
#define LR_VIDEO_BATCH_SIZE            6
#define LR_APP_JETSAM_EST_BYTES        3180000000ULL /* ~2.96 GiB standard budget (no IML) */
#define LR_HEAP_SLOT_BYTES             113246208ULL  /* 108.00 MiB .placement/.untracked */
#define LR_APPLE8_MAX_TEX_EDGE         16384U
#define LR_APPLE8_TG_MEM_MAX_BYTES     32768U
#define LR_DARWIN_PAGE_BYTES           16384U

/* Sensors — Format 54 (iPhone 15 Plus) */
#define LR_WIDE_WIDTH                  4032U
#define LR_WIDE_HEIGHT                 3024U
#define LR_UW_RAW_WIDTH                4224U
#define LR_UW_RAW_HEIGHT               3024U
#define LR_UW_ACTIVE_TOP               0U
#define LR_UW_ACTIVE_LEFT              96U
#define LR_UW_ACTIVE_BOTTOM            3024U
#define LR_UW_ACTIVE_RIGHT             4128U
#define LR_DNG_BLACK_LEVEL             528.0f
#define LR_DNG_WHITE_LEVEL             4095.0f
#define LR_CLIP_NOM_WIDE               0.855f
#define LR_CLIP_NOM_UW                 0.893f
#define LR_CLIP_POSTBL_WIDE            0.83354f /* (0.855*4095 - 528) / (4095 - 528) */
#define LR_CLIP_POSTBL_UW              0.87716f /* (0.893*4095 - 528) / (4095 - 528) */
#define LR_CSAFE_WIDE                  0.78353f /* 0.94 * 0.83354 */
#define LR_CSAFE_UW                    0.82453f /* 0.94 * 0.87716 */
#define LR_MAX_BRACKET_PER_CALL        8U

/* Canonical output grids */
#define LR_GRID_12MP_W                 4032U
#define LR_GRID_12MP_H                 3024U
#define LR_GRID_48MP_W                 8064U
#define LR_GRID_48MP_H                 6048U
#define LR_GRID_100MP_W                11520U /* mod 64 canonical (opt 512-exact: 11584x8688) */
#define LR_GRID_100MP_H                8640U
#define LR_GRID_200MP_4X_W             16128U /* exact 4.0x */
#define LR_GRID_200MP_4X_H             12096U
#define LR_GRID_200MP_TILE_W           16384U /* tile-exact 4.0635x (max edge!) */
#define LR_GRID_200MP_TILE_H           12288U

/* Tiled OOC aprons (Pass A: MFSR; Pass B: B1 NR -> B2 linear RL -> B3 TM) */
#define LR_TILE_NORMAL                 1024U
#define LR_TILE_FALLBACK               512U
#define LR_APRON_PASS_A                40U    /* 48U when 5x5 min-filter active */
#define LR_APRON_PASS_A_MIN5           48U
#define LR_APRON_PASS_B                80U    /* 48U T13 + 32U T7 splitLevel=3 */
#define LR_APRON_T7_SPLIT3             32U
#define LR_APRON_T7_STANDALONE_J8      512U   /* rounded from 508 for 128-aligned origin */
#define LR_APRON_T12_MLRI_PASS         6U
#define LR_APRON_T12_MLRI_FUSED        10U

/* Sentinels & Flags */
#define LR_BIG_VAR_SENTINEL            1.0e6f
#define LR_FLAG_PARTIAL_CLIP           (1U << 0)
#define LR_FLAG_ALL_CLIPPED            (1U << 1)
#define LR_FLAG_NO_VALID_SAMPLE        (1U << 2)
#define LR_FLAG_GHOST_REJECTED         (1U << 3)

/* Applied-processing flags passed into Track 11 DNG/HEIF writer */
#define LR_APPLIED_GAINMAP             (1U << 0)
#define LR_APPLIED_WARP                (1U << 1)
#define LR_APPLIED_WB                  (1U << 2)
#define LR_APPLIED_GREENEQ             (1U << 3)

/* DNG 1.4 / TIFF Tag IDs */
#define LR_DNG_PHOTOMETRIC_LINEAR_RAW  34892U
#define LR_DNG_TAG_BASELINE_EXPOSURE   50730U /* SRATIONAL */
#define LR_DNG_TAG_LINEAR_RESP_LIMIT   50734U /* RATIONAL (NOT 50712 LinearizationTable!) */
#define LR_DNG_TAG_OPCODE_LIST_2       51009U /* 0xC741, GainMap ID=9, big-endian */
#define LR_DNG_TAG_OPCODE_LIST_3       51022U /* 0xC74E, WarpRectilinear, big-endian (NOT 51010!) */
#define LR_DNG_TAG_NOISE_PROFILE       51041U /* 0xC761, 6x DOUBLE */

/* HEIF / ISO 21496-1 Gain Map `colr/nclx` canonical tuple */
#define LR_NCLX_PRIMARIES_P3_D65       12U
#define LR_NCLX_TRANSFER_SRGB          13U
#define LR_NCLX_MATRIX_BT709           1U
#define LR_NCLX_FULL_RANGE             1U
#define LR_TMAP_BYTES_1CH              62U    /* 61 B bare + 1 B tmap_version=0 */
#define LR_TMAP_BYTES_3CH              142U   /* 141 B bare + 1 B tmap_version=0 */

/* Checkpoint header magic ("LRAWCHK1" little-endian bytes) */
#define LR_CKPT_MAGIC_LO               0x5741524CU /* "LRAW" */
#define LR_CKPT_MAGIC_HI               0x314B4843U /* "CHK1" */
#define LR_CKPT_VERSION                1U
#define LR_CKPT_HEADER_BYTES           128U

/* CFA Pattern IDs */
#define LR_CFA_BGG4                    0U /* 1x Wide: BGGR (0x16u) */
#define LR_CFA_RGG4                    1U /* 0.5x UW: RGGB (0x94u) */

/* =========================================================================
 * 2. Host <-> Disk <-> Swift Telemetry Structs (contain lr_f64: host/C only)
 * ========================================================================= */

#ifndef __METAL_VERSION__

/* Exactly 136 bytes, align 8 — sequential records in telemetry/frames.bin */
typedef struct {
    lr_u64 byteLength;            /*   0..  7 */
    lr_f64 ptsSyncSec;            /*   8.. 15 raw synchronizationClock */
    lr_f64 ptsHostSec;            /*  16.. 23 raw un-offset host PTS (T3 adds ptsOffset ONCE) */
    lr_f64 exposureStartHostSec;  /*  24.. 31 convenience row-0 SOE = ptsHostSec + ptsOffset */
    lr_f64 exposureDurationSec;   /*  32.. 39 */
    lr_f64 readoutDurationSec;    /*  40.. 47 */
    lr_f64 willCaptureHostSec;    /*  48.. 55 diagnostic only */
    lr_f64 didCaptureHostSec;     /*  56.. 63 diagnostic + burst trigger */
    lr_u32 frameIndex;            /*  64.. 67 */
    lr_u32 crc32;                 /*  68.. 71 */
    lr_u32 observedMaxADU;        /*  72.. 75 */
    lr_u32 gyroStartIdx;          /*  76.. 79 */
    lr_u32 gyroCount;             /*  80.. 83 */
    lr_f32 iso;                   /*  84.. 87 */
    lr_f32 evBias;                /*  88.. 91 */
    lr_f32 blackLevelMean;        /*  92.. 95 */
    lr_f32 whiteLevel;            /*  96.. 99 */
    lr_f32 wbGainR;               /* 100..103 */
    lr_f32 wbGainG;               /* 104..107 */
    lr_f32 wbGainB;               /* 108..111 */
    lr_f32 lensPosition;          /* 112..115 (-1.0 if fixed focus) */
    lr_u16 burstIndex;            /* 116..117 */
    lr_u16 sequenceCount;         /* 118..119 (1-based) */
    lr_u16 codec;                 /* 120..121 (0=raw16, 1=packed14, 2=packed12, 3=rdpcm16) */
    lr_u16 flags;                 /* 122..123 bit0=ok bit1=clipWarn bit2=clockAnom bit3=oisOn */
    lr_f32 dngScaleFactor;        /* 124..127 0.25 (14b 0x3FFF) or 1.0 (12b 0x0FFF) */
    lr_u8  rawShift;              /* 128      0=LSB-aligned, 2=MSB-aligned 14b >> 2 */
    lr_u8  _pad0;                 /* 129 */
    lr_u16 _pad1;                 /* 130..131 */
    lr_u32 reserved;              /* 132..135 */
} FrameTelemetryRecord;

/* Exactly 96 bytes, align 8 — sequential records in telemetry/gyro.bin */
typedef struct {
    lr_f64 timestampHostSec;      /*  0.. 7 CMDeviceMotion.timestamp (mach_absolute_time sec) */
    lr_f64 qx, qy, qz, qw;        /*  8..39 Device -> World quaternion */
    lr_f64 rx, ry, rz;            /* 40..63 bias-removed rotationRate (rad/s) */
    lr_f32 gx, gy, gz;            /* 64..75 gravity (g) */
    lr_f32 ax, ay, az;            /* 76..87 userAcceleration (g) */
    lr_u32 flags;                 /* 88..91 bit0=valid bit1=interpolated */
    lr_u32 _pad;                  /* 92..95 */
} LrawGyroSample;

/* Exactly 128 bytes, align 8 — Application Support/LumenRaw/InFlight/seg_XXXX.lrawchk */
typedef struct {
    lr_u32 magicLo;               /*   0..  3 LR_CKPT_MAGIC_LO ("LRAW") */
    lr_u32 magicHi;               /*   4..  7 LR_CKPT_MAGIC_HI ("CHK1") */
    lr_u32 version;               /*   8.. 11 LR_CKPT_VERSION (1) */
    lr_u32 headerCRC32C;          /*  12.. 15 CRC32C over bytes 16..127 */
    lr_u32 payloadCRC32C;         /*  16.. 19 CRC32C over raw payload */
    lr_u32 modeID;                /*  20.. 23 0=LightTrails, 1=MotionSmooth, 2=Bulb */
    lr_u32 width;                 /*  24.. 27 */
    lr_u32 height;                /*  28.. 31 */
    lr_u32 chunkIndex;            /*  32.. 35 */
    lr_u32 framesInChunk;         /*  36.. 39 */
    lr_u64 totalFrames;           /*  40.. 47 */
    lr_f64 elapsedSec;            /*  48.. 55 */
    lr_f64 startHostSec;          /*  56.. 63 */
    lr_f32 iso;                   /*  64.. 67 */
    lr_f32 frameShutterSec;       /*  68.. 71 */
    lr_f32 exposureScale;         /*  72.. 75 */
    lr_f32 kappaDark;             /*  76.. 79 */
    lr_u32 pixelFormat;           /*  80.. 83 0=rgba32F, 1=2xr32F_ds, 2=rgba32F+r32F */
    lr_u32 cfaPattern;            /*  84.. 87 0=bgg4, 1=rgg4 */
    lr_u32 appliedFlags;          /*  88.. 91 LR_APPLIED_* */
    lr_u32 payloadPlanes;         /*  92.. 95 */
    lr_u64 payloadByteCount;      /*  96..103 */
    lr_u64 reserved[3];           /* 104..127 */
} LrawCheckpointHeader;

LR_STATIC_ASSERT(sizeof(FrameTelemetryRecord) == 136, "FrameTelemetryRecord must be 136 B");
LR_STATIC_ASSERT(offsetof(FrameTelemetryRecord, dngScaleFactor) == 124, "dngScaleFactor offset");
LR_STATIC_ASSERT(offsetof(FrameTelemetryRecord, rawShift) == 128, "rawShift offset");
LR_STATIC_ASSERT(sizeof(LrawGyroSample) == 96, "LrawGyroSample must be 96 B");
LR_STATIC_ASSERT(offsetof(LrawGyroSample, gx) == 64, "gx offset");
LR_STATIC_ASSERT(offsetof(LrawGyroSample, flags) == 88, "flags offset");
LR_STATIC_ASSERT(sizeof(LrawCheckpointHeader) == 128, "LrawCheckpointHeader must be 128 B");
LR_STATIC_ASSERT(offsetof(LrawCheckpointHeader, payloadByteCount) == 96, "payloadByteCount offset");

#endif /* !__METAL_VERSION__ */

/* =========================================================================
 * 3. Shared CPU <-> GPU Metal Compute Uniform Structs (float/uint only!)
 * ========================================================================= */

/* 80 bytes, align 4 — Phase 2/3/4 RAW & 10-bit video linearization */
typedef struct {
    lr_f32 blackLevel0, blackLevel1, blackLevel2, blackLevel3; /*  0..15 CFA order */
    lr_f32 invWhiteSpan;    /* 16..19 1.0f / (whiteLevel - blackLevel) */
    lr_f32 physClipPostBL;  /* 20..23 0.83354f (1x) | 0.87716f (0.5x) | 0.92f (ISP) */
    lr_f32 exposureScale;   /* 24..27 (t_ref * iso_ref) / (t_i * iso_i) */
    lr_f32 hlgWhiteScale;   /* 28..31 3.774f for HLG scene-referred, else 1.0f */
    lr_u32 rawMask;         /* 32..35 0x3FFFu (14b) | 0x0FFFu (12b) */
    lr_u32 rawShift;        /* 36..39 0u (LSB) | 2u (MSB >> 2) */
    lr_f32 dngScaleFactor;  /* 40..43 0.25f (14b) | 1.0f (12b) */
    lr_u32 transferID;      /* 44..47 0=linear, 1=sRGB/P3, 2=BT709, 3=HLG_invOETF */
    lr_u32 ycbcrMatrixID;   /* 48..51 0=BT601, 1=BT709, 2=BT2020 */
    lr_u32 isFullRange;     /* 52..55 1=xf20/420f, 0=x420/420v */
    lr_f32 chromaOffsetX;   /* 56..59 0.0f | -0.25f */
    lr_u32 cfaPattern;      /* 60..63 0=bgg4, 1=rgg4 */
    lr_u32 gamutID;         /* 64..67 0=P3_D65, 1=Rec2020, 2=sRGB->P3 */
    lr_u32 is10Bit;         /* 68..71 1=xf20/x420 (>>6), 0=8-bit */
    lr_f32 cometDecay;      /* 72..75 per-observation decay from sensor PTS, 0 = use batch default */
    lr_u32 _pad1;           /* 76..79 */
} LRLinearizeParams;

/* 80 bytes, align 4 — Phase 2 Mode A: Light Trails */
typedef struct {
    lr_f32 lumaW0, lumaW1, lumaW2, beta;   /*  0..15 P3/R2020 weights + LSE beta=12.0f */
    lr_f32 tauBgAbs;                       /* 16..19 0.025f */
    lr_f32 kBg;                            /* 20..23 3.5f */
    lr_f32 kDark;                          /* 24..27 4.5f */
    lr_f32 tauTrailAbs;                    /* 28..31 0.04f (1x) | 0.035f (0.5x) */
    lr_f32 kTrail;                         /* 32..35 5.0f */
    lr_f32 sigmaFloor;                     /* 36..39 0.004f */
    lr_f32 cGuard;                         /* 40..43 0.92f (ISP) | 0.830f/0.870f (RAW) */
    lr_f32 decayGamma;                     /* 44..47 1.0f | 2^(-1/(fps*tauHalf)) */
    lr_f32 hdrCap;                         /* 48..51 8.0f */
    lr_u32 frameIndex;                     /* 52..55 */
    lr_u32 warmupFrames;                   /* 56..59 15 */
    lr_u32 nBgCap;                         /* 60..63 1800 */
    lr_u32 blendMode;                      /* 64..67 0=chromaticitySoftMax, 1=energyAdditive */
    lr_u32 _pad0, _pad1, _pad2;            /* 68..79 */
} LRLightTrailParams;

/* 64 bytes, align 4 — Phase 2 Mode B: Motion Smooth / Virtual ND */
typedef struct {
    lr_f32 lumaW0, lumaW1, lumaW2, shotNoiseA; /*  0..15 */
    lr_f32 readNoiseB;                         /* 16..19 */
    lr_f32 motionScale;                        /* 20..23 1.0f (crowd) | 2.0f (water) */
    lr_f32 huberK;                             /* 24..27 1.345f (default) | 2.0f (water) */
    lr_f32 tukeyC;                             /* 28..31 4.685f */
    lr_u32 estimator;                          /* 32..35 0=Huber, 1=Tukey, 2=Tukey+P2 */
    lr_u32 frameIndex;                         /* 36..39 */
    lr_u32 warmupFrames;                       /* 40..43 12 */
    lr_u32 rejectRunLimit;                     /* 44..47 60 */
    lr_u32 _pad0, _pad1, _pad2, _pad3;         /* 48..63 */
} LRMotionSmoothParams;

/* 32 bytes, align 4 — P^2 streaming quantile state (half-res = 93.02 MiB @ 12MP) */
typedef struct {
    lr_f32 q[5];   /*  0..19 min, Q1, median, Q3, max */
    lr_u16 n[5];   /* 20..29 ranks (max 65535 frames) */
    lr_u16 _pad;   /* 30..31 */
} LRP2State;

/* 8 bytes, align 4 — Sparse hot-pixel dark entry */
typedef struct {
    lr_u32 linearIdx; /* 0..3 */
    lr_f32 darkRate;  /* 4..7 */
} LRSparseDarkEntry;

/* 96 bytes, align 4 — Phase 2 Mode C: Low-Light Bulb (row-major 3x3 inverse warp) */
typedef struct {
    lr_f32 sigmaReadLin;    /*  0.. 3 */
    lr_f32 shotNoiseA;      /*  4.. 7 */
    lr_f32 kNegGuard;       /*  8..11 6.0f -> floor = -6.0f * sigmaReadLin */
    lr_f32 kTempReject;     /* 12..15 5.5f (0 = disabled for meteors) */
    lr_f32 kappaDark;       /* 16..19 [0.25..16.0] */
    lr_f32 frameShutterSec; /* 20..23 */
    lr_f32 exposureScale;   /* 24..27 1.0f */
    lr_u32 frameIndex;      /* 28..31 */
    lr_u32 useAlignment;    /* 32..35 */
    lr_u32 cfaPattern;      /* 36..39 */
    lr_u32 width;           /* 40..43 */
    lr_u32 height;          /* 44..47 */
    /* Row-major 3x3 dst->src homography (zero float3x3 48-byte padding ambiguity) */
    lr_f32 warpInv[9];      /* 48..83 */
    lr_u32 _pad0, _pad1, _pad2; /* 84..95 */
} LRBulbParams;

/* 32 bytes, align 4 — Phase 3: Track 7 Fast Local Laplacian remapping params */
typedef struct {
    lr_f32 gMin;      /*  0.. 3 P0.1 log2(Y/0.18), >= -14.0 */
    lr_f32 gMax;      /*  4.. 7 P99.9 log2(Y/0.18), <= +10.0 */
    lr_f32 invDeltaG; /*  8..11 K / (gMax - gMin) */
    lr_f32 gK;        /* 12..15 current slice reference g_k */
    lr_f32 alpha;     /* 16..19 Natural=0.85, Balanced=0.65, Deep=0.45 */
    lr_f32 beta;      /* 20..23 Natural=0.42, Balanced=0.30, Deep=0.22 */
    lr_f32 sigmaR;    /* 24..27 EV threshold: 2.00 / 1.50 / 1.20 */
    lr_f32 tau;       /* 28..31 smoothstep half-width fraction = 0.15 */
} LRLLFParams;

/* 48 bytes, align 4 — Phase 3: Track 8 ISO 21496-1 Gain Map synthesis params */
typedef struct {
    lr_f32 lumaW0, lumaW1, lumaW2, baseHeadroomLog2; /*  0..15 P3 weights + 0.0 */
    lr_f32 altHeadroomLog2;   /* 16..19 e.g. 3.0f (8x = 1600 nits) */
    lr_f32 gainMapMin;        /* 20..23 log2 min */
    lr_f32 gainMapMax;        /* 24..27 log2 max */
    lr_f32 gamma;             /* 28..31 > 0 */
    lr_f32 baseOffset;        /* 32..35 k_SDR = 1/64 (0.015625f) */
    lr_f32 altOffset;         /* 36..39 k_HDR = 1/64 (0.015625f) */
    lr_u32 isMultiChannel;    /* 40..43 0=1-ch luma, 1=3-ch RGB */
    lr_u32 _pad0;             /* 44..47 */
} LRGainMapSynthParams;

/* 128 bytes, align 4 — Phase 4: Track 9 Wronski MFSR gather tile uniforms */
typedef struct {
    lr_i32 outTileOriginX, outTileOriginY; /*  0.. 7 */
    lr_i32 outFullW, outFullH;             /*  8..15 */
    lr_i32 inROIW, inROIH;                 /* 16..23 */
    lr_i32 inROIOriginX, inROIOriginY;     /* 24..31 */
    lr_i32 inFullW, inFullH;               /* 32..39 */
    lr_f32 invScaleX, invScaleY;           /* 40..47 */
    lr_f32 flowGridScaleX, flowGridScaleY; /* 48..55 */
    lr_f32 supportRadius;                  /* 56..59 default 2.0f (2.5-3.0 high ISO) */
    lr_u32 cfaPattern;                     /* 60..63 0=bgg4, 1=rgg4 */
    lr_f32 hRefToN[9];                     /* 64..99 -> keep <= 112 B below */
    lr_f32 jNToRef[4];                     /* 100..115 */
    lr_u32 appliedFlags;                   /* 116..119 */
    lr_u32 _pad0, _pad1;                   /* 120..127 */
} LRMFSRGatherUniforms;

LR_STATIC_ASSERT(sizeof(LRLinearizeParams) == 80, "LRLinearizeParams must be 80 B");
LR_STATIC_ASSERT(sizeof(LRLightTrailParams) == 80, "LRLightTrailParams must be 80 B");
LR_STATIC_ASSERT(sizeof(LRMotionSmoothParams) == 64, "LRMotionSmoothParams must be 64 B");
LR_STATIC_ASSERT(sizeof(LRP2State) == 32, "LRP2State must be 32 B");
LR_STATIC_ASSERT(sizeof(LRSparseDarkEntry) == 8, "LRSparseDarkEntry must be 8 B");
LR_STATIC_ASSERT(sizeof(LRBulbParams) == 96, "LRBulbParams must be 96 B");
LR_STATIC_ASSERT(sizeof(LRLLFParams) == 32, "LRLLFParams must be 32 B");
LR_STATIC_ASSERT(sizeof(LRGainMapSynthParams) == 48, "LRGainMapSynthParams must be 48 B");
LR_STATIC_ASSERT(sizeof(LRMFSRGatherUniforms) == 128, "LRMFSRGatherUniforms must be 128 B");

#endif /* LUMENRAW_ABI_H */
