# LumenRaw — Core Contracts & Single Source of Truth

All phases (`PRO`, `LONG EXP`, `HDR`, `ULTRA HD`) compile against this contract and `SharedABI/LumenRawABI.h`. **Never deviate from constants, pixel formats, color-space handoffs, or ABI sizes below.**

---

## 1. Verified Hardware Table — iPhone 15 Plus (`iPhone15,5`, iOS 27.3, Format 54)

| Parameter | `1× Wide` (`builtInWideAngleCamera`) | `0.5× Ultra Wide` (`builtInUltraWideCamera`) | Implementation Notes |
|---|---|---|---|
| **Pixel Format / CFA** | `bgg4` (`BGGR`, `0x16u`), 14-bit → 12-bit DNG | `rgg4` (`RGGB`, `0x94u`), 14-bit → 12-bit DNG | Runtime `(dngScaleFactor, rawShift, rawMask)` from `FrameTelemetryRecord` (`0.25/0/0x3FFFu` vs `1.0/0/0x0FFFu`) |
| **Raw Buffer / Active Area** | `4032 × 3024` (`12,192,768 px`) | `4224 × 3024` (**`12,773,376 px`**), `ActiveArea = [0, 96, 3024, 4128]` | Even `96 px` left offset preserves `RGGB` parity; active crop = `4032 × 3024` |
| **Row Bytes (`u16`)** | `8,064 B` (`%128 == 0`, `%256 == 128`) | `8,448 B` (`%256 == 0`) | Always check `CVPixelBufferGetBytesPerRow` vs `minimumLinearTextureAlignment` |
| **Single Plane Bytes** | `r16U`: `23.26 MiB` · `r32F`: `46.51 MiB` · `rgba32F`: `186.05 MiB` | `r16U`: `24.36 MiB` · **`r32F`: `48.73 MiB`** · **`rgba32F`: `194.91 MiB`** | `rgba16F` (active 12 MP) = `93.02 MiB` |
| **DNG `BlackLevel` / `WhiteLevel`** | `528` / `4095` (span `3,567`) | `528` / `4095` (span `3,567`) | Verify scalar vs 4-element `0xC61A` per frame (`[VERIFY-iOS27.3]`) |
| **Physical Clip (Nominal / Post-BL)** | **`0.855` / `0.83354`** (`c_safe = 0.78353`) | **`0.893` / `0.87716`** (`c_safe = 0.82453`) | `(W_nom*clip - B)/(W_nom - B)`; `c_safe = 0.94 * c_clip_norm` |
| **ISO / Shutter / Focus / OIS** | `35–7840`, `15 µs – 1.0 s`, AF, Sensor-Shift OIS, `f/1.6` | `18–1728`, `15 µs – 1.0 s`, fixed focus, no OIS, `f/2.4` | Wide ISO `35` unresolved, Ultra Wide ISO `18` consistent with analog gain (§7) |
| **Focal Length (`f_px` @ 4032 w)** | `~26 mm` eq, **`f_px ≈ 2,980 px`** | `~13 mm` eq, `p ≈ 1.00–1.06 µm`, **`f_px ≈ 1,455–1,514 px`** | Always derive `f_px` live from `K` (`CameraIntrinsicMatrix`) |
| **48 MP ISP Still / Bracket Cap** | `8064 × 6048` ISP still, `maxBracketedCapturePhotoCount = 8`, no ProRAW | `maxBracketedCapturePhotoCount = 8` | Chaining `⌈N/8⌉` bursts bypasses 8-frame cap |
| **Video (`AVCaptureVideoDataOutput`)** | `420f` on Format 54 (Build 7), see §7 | Same | **NO `x422`, NO Apple Log** on non-Pro iPhone 15 Plus |
| **`ImageIO` Encoders** | `HEIC`, `JPEG`, `TIFF` | Same | **NO `com.adobe.raw-image` destination** → custom DNG 1.4 writer |
| **GPU (`G15P` / `MTLGPUFamily.apple8`)** | 5 cores (640 ALUs), ~1.79 FP32 / ~3.58 FP16 TFLOPS, 51.2 GB/s LPDDR5, 32-thread SIMD, 1024 thr/tg, **32 KB** tg/imageblock pool | `supports32BitFloatFiltering == false`, `readWriteTextureTier == 2`, `16,384 px` max 2D edge | Use MSL 3.x baseline; Metal 4 (`MTL4CommandQueue`) optional only |

---

## 2. Canonical Output Grids, Staging Paths & Binary Constants

- **Output Resolutions:**
  - `12 MP`: `4032 × 3024`
  - `48 MP` (`2.0×`): `8064 × 6048`
  - **`100 MP` (canonical):** **`11520 × 8640`** (`mod 64`, `99.53 MP`; `11584 × 8688` optional `512`-tile-exact variant)
  - **`200 MP` (canonical):** **`16128 × 12096`** (`4.0×` exact, `195.08 MP`) **and** **`16384 × 12288`** (`4.0635×` tile-exact, `201.33 MP`, hits `16,384 px` edge hard cap — **zero apron fits full-frame!**)
- **Disk Paths (NO `tmp/` or `Caches/` — prevents `SIGBUS` eviction on `mmap`):**
  - Burst staging: `Application Support/LumenRaw/Staging/<UUID>.lrawstack/`
  - Long-exp checkpoints: `Application Support/LumenRaw/InFlight/seg_XXXX.lrawchk` (`128 B` header magic **`"LRAWCHK1"`** + CRC32C)
  - Both directories: set `URLResourceValues.isExcludedFromBackup = true` and `FileProtectionType.completeUntilFirstUserAuthentication`.
  - Use `F_NOCACHE` (`fcntl(fd, F_NOCACHE, 1)`) for large sequential `pread`/`pwrite` so iOS unified buffer cache does not inflate `phys_footprint`.
- **Apple `Compression` Note:** Valid IDs are `LZ4`, `LZ4_RAW`, `LZFSE`, `LZMA`, `ZLIB`, `BROTLI` only (**NO `COMPRESSION_ZSTD`**, NO invented IDs). For DNG `Compression = 8` (Deflate), use **`libz` RFC 1950** (zlib header + Adler-32), NOT raw `COMPRESSION_ZLIB`.
- **DNG 1.4 / TIFF Critical Tags:** Classic little-endian `II` / `0x002A` (`BigTIFF` gate `> 3.90 GiB`); `PhotometricInterpretation (262) = 34892` (`LinearRaw`); `BaselineExposure (50730)` = **`SRATIONAL`**; `LinearResponseLimit (50734)` = `RATIONAL` (**NEVER `50712`** `LinearizationTable`!); `OpcodeList2 (51009, 0xC741)`; **`OpcodeList3 (51022, 0xC74E)`** (**NEVER `51010`!**); `NoiseProfile (51041, 0xC761)` = 6× `DOUBLE`. Raw single-shot DNG uses `BlackLevel=528, WhiteLevel=4095`; **merged linear DNG uses `BlackLevel=0, WhiteLevel=65535`** (strip `OpcodeList2/3` when `{gainMapApplied, warpApplied}` set!).
- **HEIF grid and ISO 21496-1**. The measured iOS profile uses an essential `colr` per item. The SDR `pitm` grid carries a Display P3 ICC profile (`prof`). The `tmap` accepts essential full-range `colr:nclx (12,16,6,1)` or the native iOS 27.3.1 `colr:prof` Display P3 PQ ICC v4 RGB display profile. Its `cicp` tag is `(12,16,0,1)` because ICC describes RGB. Check the declared length, tag bounds, D50 white and LUT transform. The gain grid uses `nclx (2,2,2,1)`. Resolve `iref/dimg` from `tmap` to the base and gain IDs in that order. Resolve its 62 or 142 byte payload through `iloc`. Require alternate headroom ≥ 0.15 EV and a half-width, half-height map for 12 MP and 48 MP export after cropping.
- **Phase 3 noise inversion**. Use the Mäkitalo–Foi 2013 exact unbiased inverse (EUI) lookup described in Phase 3. Its 256 `r32Float` entries take 1 KiB. Exclude censored samples.
- **Phase 4**. Wronski robustness includes noise-corrected 3×3 local color variance. Use tiled gather and output for every resolution including 48 MP. Two full 8064 × 6048 float4 accumulators alone require 1,488.375 MiB.

---

## 3. Unified Peak RAM & `MTLHeap` Budget Table

| Mode / Allocation | Backing | Peak `MiB` | Peak `MB` | Limit / Margin |
|---|---|---:|---:|---|
| iOS UIKit/SwiftUI + Swift 6 + Metal driver baseline | Anon/Shared | `165.0` | `173.0` | Always resident |
| Track 5 Live Metering (steady / w/ `-4 EV` probe) | `r16U`/`rg16U` | `8.13` / `32.49` | `8.5` / `34.1` | `< 35 MiB` |
| Track 3 Alignment (Live fused / Offline fused) | `r16F`/`r32F`/`rg16F` | `75.1` / `251.8` | `78.7` / `264.0` | `< 120 MB` Live |
| Track 1 `.lrawstack` Staging Alone (`F_NOCACHE`) | Clean mmap | `147.7` | `154.9` | `< 150 MiB` (`385.7 MiB` capture app) |
| Track 2 Long-Exp Capture (worst-case video / RAW Bulb) | `rgba32F` chunks | `745.6–1,024.5` | `781.8–1,074.3` | Tiled reduce: `354 MiB` |
| Track 4 Long-Exp Blend (A/B/C; streaming) | `rgba32F` / `2×r32F` | `242–922.5` (`109–171`) | `253.8–967.3` | Mode C Neumaier `93.02 MiB` |
| Track 6 Radiance Merge (12 MP `512²` FFT macro-tiles) | Planar `r32F` | `570.6` | `598.3` | `116.3 MiB` output planes |
| Track 12 Bayer Front-End (tiled / full `rgba16F`) | `r32F` → `rgba16F` | `72.01` / `165.03` | `75.5` / `173.1` | `1024²` tile recommended |
| Track 13 Denoise + RL (tiled `P=1152 / 1184`) | `rgba32F`/`rg32F`/`r32F` | `97.0` (`101.6` aligned) | `101.7` (`~145.3` res.) | Constant `O(tile_area)` 12–200 MP |
| Track 7 Tone Map (12 MP Rec A hybrid / Mertens / all-r32F) | `r16F` + `r32F` | `449.6` / `511.6` / `527.1` | `471.5` / `536.5` / `552.7` | `< 520 MB` tiled 200 MP |
| Track 8 Gain Map (12 MP 1-ch/3-ch; 200 MP tiled) | `r8`/`rg16F`/`rgba32F` | `37.9–58.3` / `50.1` | `39.7–61.1` / `52.5` | `52.0 MiB` reserved in T10 |
| Track 9 Wronski MFSR (dedicated @ `T=1024`) | In T10 heap | `175.9` (`≤240`) | `184.4` | Reuses T10 `108.00 MiB` heap |
| Track 11 DNG16 / HEIF Muxer (**sequential only!**) | `pwrite` / `VT` | `131.4` / `115.4–136` | `137.8` / `142.6` | **Never concurrent** (`267.8 MiB`) |
| **Track 10 200 MP Full Engine (`T=1024`, 2-in-flight)** | **`2 × 108.00 MiB` heaps** | **`1,044.0`** | **`1,094.7`** | **`−405.3 MB` vs `1,500 MB` cap** |
| Track 10 Fallback (`T=512`, `avail < 800 MB`) | `2 × 32.00 MiB` heaps | `784.0` | `822.1` | Emergency jetsam-safe path |
| Track 1 Multi-Recipe Combiner (200 MP + Compare) | Disk-backed DAG | `1,215.5` | `1,274.5` | `−225.5 MB` vs `1,500 MB` cap |

**`MTLHeap` Rule:** Use `MTLHeapType.placement` + `MTLHazardTrackingMode.untracked` (`2 × 108.00 MiB` = `113,246,208 B`, `16,384 B` aligned). **Do NOT rely on `makeAliasable()`** on `.placement` heaps (no-op); synchronize every phase reuse explicitly with `MTLFence` (intra-encoder/CB) or `MTLSharedEvent` (inter-CB). Wrap every tile iteration in `autoreleasepool {}` and cap in-flight command buffers at `2`.

---

## 4. Canonical Color-Space & Pipeline Handoff Contract

```
Raw Capture (r16Uint bgg4/rgg4, FrameTelemetryRecord.dngScaleFactor/rawShift)
  │
  ├─► [Track 6] Planar Bayer Merge (e_ref-norm r32Float L_out + r32Float sigma2_L + r16Uint flags)
  │             Sentinel: BIG_VAR = 1e6 on FLAG_ALL_CLIPPED
  ▼
[Track 12] Universal Bayer Front-End (BlackSub → BadPx → OpcodeList2 GainMap → Gr/Gb Eq → ClipMask → Demosaic → HR)
  │
  ├──► Branch A (Raw/Archival): UN-WB'd Camera-Native RGB + {gainMapApplied, warpApplied, wbApplied, greenEqApplied}
  │       └─► [Track 11-A] Tiled 16-bit Linear DNG 1.4 (`LinearRaw 34892`, B=0, W=65535; strip OpcodeList2/3 if baked!)
  │
  └──► Branch B (Display/HDR): WB → Linear Rec.2020 (0.18 mid-gray anchored, rgba32Float)
          └─► [Track 13] Pass B1: Oklab Chroma-Only NR (opt GAT luma) ─► Pass B2: Damped RL + 3x3 Clamp (LINEAR Y_lin!)
                 └─► [Track 7] Pass B3: Local Lap (splitLevel=3) / Mertens / WGIF + AgX / Oklab P3 Gamut Map
                        └─► Display P3 Linear (1.0 = diffuse white): sdrBase (rgba16Float/bgr10a2Unorm) + edrLinearBranch (rgba16Float)
                               ├─► [Track 8] ISO 21496-1 Gain Map (r8Unorm / rgb8 + 62/142 B tmap payload)
                               └─► [Track 11-B] Sequential VT Main10 HEIF grid muxer (P3 base ICC, tmap nclx 12,16,6,1)
```

**Mandatory Order Guardrails:**
1. **Track 6 outputs planar Bayer, NOT RGB.** Always route `T6 → T12 → T13 → T7 → T8`.
2. **Track 13 RL MUST execute on linear `Y_lin` BEFORE Track 7 AgX/Oklab tone mapping** (post-TM RL creates tinted halos).
3. **Never label Rec.2020/P3 pixels with Apple camera-native `ColorMatrix1/2`** in DNG (`Contract A` = camera-native + `ColorMatrix1/2`/`ForwardMatrix1/2`; `Contract B` = P3 D65 + identity/D65 matrix).

---

## 5. Apple8 (`A16`) Metal Rules & Reusable MSL Helpers

### 5.1 Precision Boundaries (IEEE-754 Proofs)
- **`half` (`fp16`):** 11 significand bits (`ε = 9.77e-4`), normal `[6.10e-5, 65504]`, subnormal min `5.96e-8`.
  - **24 EV linear** = `2^24 = 16,777,216` (**exceeds `half` max by `256.13×`**!). Normalized to `max = 1.0`, `-20 EV = 9.54e-7` drops into **5-bit subnormals** (severe banding / shadow collapse).
  - **10-min @ 30 fps (`18,000` frames):** `half` adding `1.0` **stalls at `sum = 2048` (`68.27 s`)!**
  - **Log2 `half`:** Valid (`[-20, +16]` EV step `< 0.008 EV`) — allowed for guidance pyramids (`T7`) and compact `tileFlow` (`rg16Float`).
- **`float` (`fp32`):** 24 significand bits (`ε = 1.19e-7`). Naive `float32` adding `0.0005` into `sum = 18,000` drops 100% of tail signal (`err = -0.1911` in golden vector vs `-5.30e-5` with Neumaier double-single!).
  - **Modes A/B:** Welford online mean in `rgba32Float`.
  - **Mode C (unbounded photon sum):** **Neumaier double-single (`S_hi`, `S_lo` `2×r32Float`)** compiled with **`MTL_FAST_MATH = NO`**!
- **Variance textures (`sigma2_L`):** Strictly `r32Float` (`1e-8` deep-shadow variance underflows `fp16` normal floor `6.1e-5`!).

### 5.2 Mandatory `read()` Helpers (`supports32BitFloatFiltering == false`)

```metal
#include <metal_stdlib>
using namespace metal;

inline uint2 clampU2(int2 p, uint2 dim) {
    return uint2(clamp(p.x, 0, int(dim.x) - 1), clamp(p.y, 0, int(dim.y) - 1));
}

inline float readBilinearR32F(texture2d<float, access::read> tex, float2 xy) {
    uint2 dim = uint2(tex.get_width(), tex.get_height());
    float2 c = clamp(xy, float2(0.0f), float2(dim) - 1.0f);
    int2 p0 = int2(floor(c));
    float2 f = c - float2(p0);
    float v00 = tex.read(clampU2(p0 + int2(0, 0), dim)).r;
    float v10 = tex.read(clampU2(p0 + int2(1, 0), dim)).r;
    float v01 = tex.read(clampU2(p0 + int2(0, 1), dim)).r;
    float v11 = tex.read(clampU2(p0 + int2(1, 1), dim)).r;
    return mix(mix(v00, v10, f.x), mix(v01, v11, f.x), f.y);
}

inline float4 readBilinearRGBA32F(texture2d<float, access::read> tex, float2 xy) {
    uint2 dim = uint2(tex.get_width(), tex.get_height());
    float2 c = clamp(xy, float2(0.0f), float2(dim) - 1.0f);
    int2 p0 = int2(floor(c));
    float2 f = c - float2(p0);
    float4 v00 = tex.read(clampU2(p0 + int2(0, 0), dim));
    float4 v10 = tex.read(clampU2(p0 + int2(1, 0), dim));
    float4 v01 = tex.read(clampU2(p0 + int2(0, 1), dim));
    float4 v11 = tex.read(clampU2(p0 + int2(1, 1), dim));
    return mix(mix(v00, v10, f.x), mix(v01, v11, f.x), f.y);
}

inline float2 neumaierAdd(float2 acc /* .x=hi, .y=lo */, float x) {
    float s = acc.x;
    float t = s + x;
    float c = acc.y + ((fabs(s) >= fabs(x)) ? ((s - t) + x) : ((x - t) + s));
    return float2(t, c);
}
```

### 5.3 Zero-Copy `CVMetalTextureCache` Pixel Format Map

| `CVPixelBuffer` FourCC | Plane 0 Format | Plane 1 Format | Unpack Rule |
|---|---|---|---|
| `bgg4` / `rgg4` (Bayer RAW) | `r16Uint` | — | `float((raw >> rawShift) & rawMask) * dngScaleFactor` |
| `xf20` (10-bit 4:2:0 full) | `r16Uint` (or `r16Unorm`) | `rg16Uint` (or `rg16Unorm`) | `((u16 >> 6) & 0x3FFu) / 1023.0f` |
| `x420` (10-bit 4:2:0 video) | `r16Uint` | `rg16Uint` | Y: `(d10 - 64.0f) / 876.0f`; CbCr: `(c10 - 512.0f) / 896.0f` (keep `941..1019`!) |
| `420f` / `420v` (8-bit 4:2:0) | `r8Unorm` | `rg8Unorm` | Full `[0,1]` vs video `(255*y - 16)/219`, `(255*c - 128)/224` |
| `32BGRA` | `bgra8Unorm` | — | Inverse sRGB / P3 OETF |

*Lifetime rule:* Retain `CVMetalTexture` inside `OwnedMTLTexture` until `MTLCommandBuffer.addCompletedHandler` fires — dropping it early lets AVFoundation recycle the underlying `IOSurface` mid-kernel. Call `CVMetalTextureCacheFlush(cache, 0)` after capture stop or memory warning.

### 5.4 Cross-Track Canonical Pixel Formats (T1–T13)
- `T1`: `r16Uint` (`raw16` 16 KB-padded) · `T2`: `r16Uint`+`rg16Uint` / `rgba32Float` chunks · `T3`: `r32Float` (`L0`), `r16Float` (`L1..L4`), `rg16Float` (`tileFlow`) · `T4`: `rgba32Float` (A/B), `2×r32Float + r32Float` (C) · `T5`: `r16Uint`+`rg16Uint` (10-bit) / `r8Uint`+`rg8Uint` (8-bit) · `T6`: planar `r32Float` `L_out` + `r32Float` `sigma2_L` + `r16Uint` `flags` · `T7`: `rgba32Float` / `r16Float` log2 pyr → `rgba16Float` · `T8`: `rgba16Float` + `r8Unorm`/`rgb8` GM · `T9`: `rgba32Float` + `r32Float` (tiled in T10) · `T10`: `2×108.00 MiB` `.placement`/`.untracked` heaps · `T11`: Raw DNG `r16Uint`, Merged DNG `uint16`, HEIF `rgba16Float`/`xf20` · `T12`: `r32Float` → `rgba16Float`/`rgba32Float` · `T13`: `rgba32Float` + `rg32Float` + `r32Float` (strictly `fp32`).

---

## 6. Swift 6 Strict Concurrency & Thermal / Jetsam Watchdog

### 6.1 Actor Isolation Graph
- `@MainActor`: SwiftUI/UIKit views, `CAMetalLayer` presentation, HUD state **only**.
- `actor CaptureEngine` (custom `DispatchSerialQueue` `unownedExecutor`): AVFoundation session & callbacks; **never** block MainActor or Cooperative Pool.
- `actor MotionEngine`: CoreMotion 100 Hz `CMDeviceMotion` → pre-allocated `SPSCRingBuffer<LrawGyroSample>` (128 B cache-line-padded head/tail, `Synchronization.Atomic<Int>`, zero ARC/malloc on callback thread!).
- `actor StackQueue`: `.lrawstack` NVMe staging, `F_NOCACHE` `pread`/`pwrite`, `RECOVERY.log`, recipe DAG scheduling.
- `actor MetalComputeEngine`: `MTLCommandQueue`, dual `108.00 MiB` `MTLHeap`s, `MTLBinaryArchive` prewarmed PSOs, `sending OwnedMTLTexture` move/epoch tokens, `Task.isCancelled` checked at every tile boundary. **NEVER call `waitUntilCompleted()` on a cooperative thread!** Use `addCompletedHandler` + `CheckedContinuation`.

### 6.2 `ProcessInfo.thermalState` & `os_proc_available_memory()` Watchdog

| Thermal / Memory State | Action |
|---|---|
| `.nominal` / `avail ≥ 1,200 MB` | Viewfinder `60 Hz`, `T = 1024`, 2 in-flight CBs, background combiner active |
| `.fair` / `800 ≤ avail < 1,200 MB` | Viewfinder `30 Hz`, pause background MFSR while shooting, mild inter-tile yield (`5 ms`), OLED dim on long-exp |
| `.serious` / `450 ≤ avail < 800 MB` | Viewfinder `15 Hz`, shrink tile **`1024 → 512`** (`32 MiB` heap), flush `CVMetalTextureCache`, 1 in-flight CB, stop live heavy filters |
| `.critical` / `avail < 450 MB` | Viewfinder `10 Hz` / black HUD, **abort new tiles**, atomically flush `"LRAWCHK1"` checkpoint via `beginBackgroundTask`, surface partial-save recovery |

---

## 7. Verified iPhone 15 Plus (iPhone15,5, iOS 27.3) Empirical Calibration Table (Build 7)

Source — USB suite `20261230-025103-444`, version `2.0.1`, OS build `24C69`. The reported `osProcAvailableMemoryBytes` was **3,183,884,592 B (3,036.4 MiB)** at the snapshot. The 6 GB device reported `physicalMemoryBytes = 5,936,807,936`. Query remaining memory again before each capture.

| Measurement | 1× Wide | 0.5× Ultra Wide |
|---|---|---|
| Format 54, 1–30 fps | `420v, 420f, BGRA, &8v0, -8v0, &8f0, -8f0, &BGA, -BGA` | Same |
| `420f` frames in 120 s at 30 / 15 fps | 3,601 / 1,800 | 3,601 / 1,800 |
| Bayer packing | `bgg4`, `rawShift=0`, `wordToDNG=0.25`, `BlackLevel=528` | `rgg4`, same packing and black level |
| `observedMaxADU` | 14,685 in packing probe, up to 15,244 in session samples | 15,857 in packing probe |
| Low ISO | ISO 35 fit inconclusive | ISO 18 consistent with analog gain, `normalizedSlopeRatio=0.9569821` |
| OpcodeList1 (51008) / OpcodeList2 (51009) | 0 B / 0 B | 0 B / 0 B |
| OpcodeList3 (51022) | 76 B, ID 3 FixVignetteRadial (56 B parameters) | 268 B, ID 14 WarpRectilinear (176 B parameters), then ID 3 FixVignetteRadial (56 B parameters) |

**Neither `xf20` nor `x420` was exposed on Format 54.** The four stream passes received 10,802 frames with zero drops, zero `OutOfBuffers`, peak footprint 137.0 MB and nominal thermal state. These measurements cover streaming alone. Both motion fits reported insufficient clean motion.

Ultra Wide’s `4224×3024` buffer has `ActiveArea [0, 96, 3024, 4128]`. Both 96 px strips were zero-padded (mean 0, SD 0) in both samples. Exclude them from optical black estimation.

**OpcodeList3 payloads** (base64, version 16973824, flags 0 for each opcode)

1× Wide, 76 B

```text
AAAAAQAAAAMBAwAAAAAAAAAAADhAB+tI4AAAAMAPGcTgAAAAQCxlteAAAADAM5+7AAAAAEAimwMgAAAAP9/PaxdEIhU/4BrjoxG4RQ==
```

0.5× Ultra Wide, 268 B

```text
AAAAAgAAAA4BAwAAAAAAAAAAALAAAAABP/BZROAAAAAAAAAAAAAAAL/S8NEIH5LjAAAAAAAAAAA/71Z4xCOBZQAAAAAAAAAAv/LaSiIZmeYAAAAAAAAAAD/pYYnmAciLAAAAAAAAAAC/qhgIE/sv+QAAAAAAAAAAv8+Z+CdtNBsAAAAAAAAAAD+4FRINjQTTAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/AAAAAAAAA/4AAAAAAAAD/gAAAAAAAAAAAAAQAAAAMBAwAAAAAAAAAAADhAC3+tYAAAAL//KDdgAAAAQCKXjSAAAADAM49i4AAAAEArP7mAAAAAP9/rz+uCcvY/4BMl17VGDg==
```
