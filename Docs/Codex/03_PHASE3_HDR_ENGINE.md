# Phase 3 Implementation Handbook — Extreme Human-Eye `HDR` + `.lrawstack` Queue & Linear DNG 1.4

Distilled from Tracks 1, 5, 6, 7, 8, 11 (DNG 1.4), 12, and 13. Read alongside `01_CORE_CONTRACTS.md`, `SharedABI/LumenRawABI.h`, and `Verification/TestVectors.json` (`phase3`).

---

## 1. Chained Multi-Burst Capture & `.lrawstack` Staging Queue (Track 1)

### 1.1 Bypassing `maxBracketedCapturePhotoCount = 8`
- Partition target `N ∈ [3, 32]` frames into `⌈N / 8⌉` `AVCapturePhotoBracketSettings` calls (`bracketedSettings.count ≤ 8` strictly!).
- **Pipeline Trigger:** Fire next burst inside `photoOutput(_:didCapturePhotoFor:)` once `CaptureReadiness == .ready` (`inFlight ≤ 2`), **NOT** waiting for `didFinishProcessingPhoto`.
- **Mandatory Lock Settings:**
  - `exposureMode = .custom` (`AVCaptureManualExposureBracketedStillImageSettings(exposureDuration:iso:)`)
  - `setWhiteBalanceModeLocked(with: gains)` — zero AWB drift between bursts
  - `setFocusModeLocked(lensPosition:)` — skip on fixed-focus `0.5× UW` (`lensPosition = -1.0`)
  - `photoOutput.isLensStabilizationDuringBracketedCaptureSupported` gate → `settings.isLensStabilizationEnabled = enableLensStab` (`true` handheld; optional `false` on rigid tripod to avoid inter-burst OIS jump)
  - `isLivePhotoCaptureEnabled = false`, `isDeferredStartEnabled = false` (`[VERIFY-iOS27.3]` if faster), `isFastCapturePrioritizationEnabled = true`, `photoQualityPrioritization = .speed` (RAW unaffected).
- **Canonical Burst EV Ordering (`B0` Spine — Track 5):**
  - **`B0` (first 8 frames):** Complete highlight-to-anchor spine `[t_hi … t_mid … t_lo_anchor]` → guarantees usable full HDR even if user moves/cancels mid-capture!
  - **`B1` (frames 9–16):** Shadow extension stops.
  - **`B2+` (frames 17–32):** DCG / repeated `1.0 s @ base ISO` virtual shadow stops.

### 1.2 Disk-Backed `.lrawstack` Layout & Byte Math
- Path: **`Application Support/LumenRaw/Staging/<UUID>.lrawstack/`** (`isExcludedFromBackup = true`, `completeUntilFirstUserAuthentication`). **NO `tmp/` or `Caches/`.**
```
<UUID>.lrawstack/
  manifest.json            # atomic fsync + rename, schemaVersion, lens, locks, frame list
  RECOVERY.log             # append-only burst commit log for crash recovery
  frames/frame_XXXX.raw16  # 16,384 B page-padded uint16 (1x: 24,395,776 B; 0.5x: 25,559,040 B)
  telemetry/frames.bin     # sequential 136 B FrameTelemetryRecord[]
  telemetry/gyro.bin       # sequential  96 B LrawGyroSample[] (4096-slot ring = 384 KiB)
  dng_meta/meta_XXXX.bin   # raw OpcodeList1/2/3 + ColorMatrix1/2 + ForwardMatrix1/2 + NoiseProfile
  recipes/<hash>.lrawtile  # content-addressed 2048x2048+halo combiner cache
```
- **Exact Unpacked Disk Sizes (`uint16`):** `8f` = `186 / 195 MiB` · `16f` = `372 / 390 MiB` · `24f` = `558 / 585 MiB` · `32f` = `744 / 780 MiB` (`1×` / `0.5×`). Idle background repack option: custom stride-2 DPCM + Rice (`~0.52–0.62×`, `~600–1,200 MB/s`) or Apple `LZFSE`/`LZ4` (**NO `COMPRESSION_ZSTD`**).
- **I/O Rules:** Sequential `F_NOCACHE` `pwrite` on capture (`32f @ 400 MB/s ≈ 1.95/2.04 s`, overlapped with burst readout); zero-copy `mmap(MAP_PRIVATE)` + `madvise(MADV_SEQUENTIAL)` → `MTLDevice.makeBuffer(bytesNoCopy:)` for combiner reads. Peak staging RAM: **`147.7 MiB`** (`385.7 MiB` total capture app).
- **Multi-Recipe Experimental Combiner:** Immutable `.lrawstack` feeds a content-addressed DAG keyed by `sha256(stackID, mergeAlgo, demosaicAlgo, denoisePreset, toneMapAlgo, gainMapCfg, outputRes)`. Lets user compare `HDR+ Wiener` vs `Patch`, `MLRI` vs `MHC` vs `HA`, `Local Lap` vs `Mertens` vs `WGIF`, and `48/100/200 MP` side-by-side (`1,215.5 MiB` peak w/ compare view) before LRU cleanup.

---

## 2. Adaptive Metering & Optimal HDR Exposure Ladder Solver (Track 5)

### 2.1 Live Metal Metering Kernel (`meterViewfinderKernel`, `8.13 MiB` Steady)
- Threadgroup-privatized `4 × 256`-bin `log2` luminance histogram (`4.35 KB` tg mem, spans `[-12, +6]` EV relative to metered AE) + `64 × 48` spatial tile max/mean grid to distinguish **tiny specular LED glints** from **broad bright sky** (never waste 6 stops protecting 1 pixel!).
- Branch explicitly on `is10Bit` (`xf20`/`x420`: `>> 6`, `(d10 - 64)/876`, `(c10 - 512)/896`; 8-bit: `[0,1]` / video ratios).
- Extract percentiles `p0.1, p1, p5, p50, p95, p99, p99.5, p99.9` + post-WB per-channel clip fraction using **`c_clip_norm = 0.83354` (`c_safe = 0.78353`) on `1×`** and **`0.87716` (`c_safe = 0.82453`) on `0.5×`**.
- Fuse with `AVCaptureDevice.exposureTargetOffset`, `iso`, `exposureDuration`, `lensAperture` (`f/1.6` `1×`, `f/2.4` `0.5×`). If `p99.9` clips on live viewfinder, fire one transient **`-4 EV` RAW overflow probe** (`32.49 MiB` peak) before committing the ladder.

### 2.2 Step-Size Theorem & Ladder Presets
- **Hasinoff/Granados SNR-dip bound:** `ΔEV_step ∈ [1.5, 3.0] EV` bounds the mid-gap SNR dip to **`≤ 9.05 dB`** (1-frame step). Prefer `2.0 EV` on Tripod MAX, `2.5–3.0 EV` Handheld.
- **Anti-banding shutter snap:** When indoor `50/60 Hz` flicker detected **and** `t ≥ T_flk`, snap durations to multiples of `10 ms` (`50 Hz`) or `8.33 ms` (`60 Hz`). Note `CMTime` uses timescale `1_000_000` (`15 µs = CMTime(value: 15, timescale: 1_000_000)`).
- **3 Presets:**
  - **`Handheld` (3–5 frames):** `t_max ≤ min(t_shake, t_motion)` (`1/30–1/60 s` `1×` w/ OIS; `1/15–1/30 s` `0.5×`), trading ISO vs shutter cleanly.
  - **`Steady` (5–8 frames, 1 burst):** Braced / mini-tripod, `≤ 8` frames, single `AVCapturePhotoBracketSettings`.
  - **`Tripod MAX` (8–24+ frames, 2–4 chained bursts):** Shutter span `15 µs → 1.0 s` (`16.02 EV`) + base-ISO sensor DR → **`20–24+ stops` total dynamic range** (`24.64/26.69 EV` DR10 on `1×`, `23.69/25.74 EV` on `0.5×` in worked astro scenes!).
- **Shadow-Stop & Virtual-Stop Stacking:**
  - `N_s = 2×–4×` repeats at darkest stop gain `+½ log2(N_s)` stops read-noise SNR (`2× → +0.5 EV`, `4× → +1.0 EV`; photon-limited regime scales `√N_s`).
  - Beyond the `1.0 s` hardware shutter cap, stack **`M` repeated `1.0 s @ base ISO`** frames (`ISO 35` `1×` / `ISO 18` `0.5×` — verify native vs extended low ISO on Day 1!) synthesizing virtual `2 s, 4 s, 8 s` stops (`+0.5 log2(M)` read-noise DR / `+log2(M)` photon equivalent).

### 2.3 Reference Worked Exposure Ladders (`1× Wide`, `f/1.6`, `ISO 35`)
- **Scene 1 — Backlit Sunset Sea (`18 EV`, `Steady` 8f, 1 burst, `~2.15 s`):** `B0`: `1/8000 s` (`EV15.84`), `1/2000 s`, `1/500 s`, `1/125 s`, `1/30 s`, `0.125 s`, `2× 0.500 s` (`EV3.87`, `+0.50 EV` RN) → shutter span `11.97 EV`, **`DR10 = 21.64 EV`** (`0.5×`: `1/4000 s`→`2× 1.0 s`, `~3.32 s`, `DR10 = 20.69 EV`).
- **Scene 2 — Interior Window Noon (`16 EV`, `Handheld` 5f, 60 Hz snap, `~0.64 s`):** `B0`: `1/4000 s`, `1/500 s`, `1/120 s` (`1×` 120 Hz), `1/30 s` (`4×` 120 Hz), `1/30 s @ ISO 140` (or `2× ISO 35` if ISO-inv!) → **`DR10 = 16.23 EV`** (`DR0 = 18.80 EV`).
- **Scene 3 — Night City Neon (`22 EV`, `Tripod MAX` 16f, 2 bursts):** `B0` spine `[1/8000 s … 1.0 s]` + `B1` virtual `1.0 s @ ISO 35` shadow stack → `> 22 EV`.
- **Scene 4 — Starry Landscape / Astro (`24 EV`, `Tripod MAX` 24f, 3 bursts):** `B0` spine + `B1` `8× 1.0 s @ ISO 35` + `B2` DCG/high-ISO `1.0 s` repeats → **`24.64/26.69 EV` DR10** (`1×`), **`23.69/25.74 EV`** (`0.5×`).

---

## 3. Noise-Optimal Radiance Merge & 2D FFT Wiener Deghosting (Track 6)

### 3.1 Affine Noise Model & Exposure-Normalized Radiance
- DNG tag `51041` (`NoiseProfile`, 6× `DOUBLE` = `[S_R, O_R, S_G, O_G, S_B, O_B]`): `Var(y) = S_{i,c} · max(y, 0) + O_{i,c}` in black-subtracted normalized `[0, 1]` units.
- Unpack raw integer pixels using runtime `(dngScaleFactor, rawShift, rawMask)` from `FrameTelemetryRecord`.
- Normalize to reference exposure `e_ref = g_ref · t_ref`: `L_i = (e_ref / e_i) · m_gm,c(x) · y_i(x)` (keep **signed** — never clamp `< 0` per frame!).
- **2-Pass Granados IRLS / BLUE Estimator:**
  - Pass 0: `w_i^(0) = e_rel^2 / (m_gm^2 · (S·max(y_i, 0) + O))`.
  - Pass 1 (eliminates Poisson variance bias!): predict `ŷ_i = e_rel · L̂^(0) / m_gm`, recompute `w_i^(1) = e_rel^2 / (m_gm^2 · (S·max(ŷ_i, 0) + O))`.
  - **Hermite Saturation Taper:** `t = clamp((y_i - τ_lo)/(τ_hi - τ_lo), 0, 1)`, `m_sat = 1 - t²(3 - 2t)` with `τ_lo = 0.88 · y_clip_norm`, `τ_hi = 0.97 · y_clip_norm` (`1×: [0.7335, 0.8085]`, `0.5×: [0.7719, 0.8508]`).
  - Default **max-channel `2×2` Bayer quad mask** when any shorter unclipped frame exists (eliminates cross-frame chroma step); switch automatically to channel-independent mask if all frames clip 1–2 channels (`FLAG_PARTIAL_CLIP` for Track 12 Tier-2 HR!).
  - **All-clipped fallback:** pick **shortest** valid frame `i_min`, output `L_sat = (e_ref · m_gm / e_min) · y_clip_norm`, set `flags |= FLAG_ALL_CLIPPED`, **`sigma2_L = BIG_VAR (1e6)`**.
  - **Exact variance map export (`r32Float`):** `sigma2_L = (Σ m_i² w_i) / (Σ m_i w_i)²` (using `m_i²` is mandatory for soft masks!).
  - *Golden Vector Check (`TestVectors.json`, `L=3.0`):* `BLUE SNR = 68.0`, masked unweighted `SNR = 52.01`, gain **`+2.33 dB`**.

### 3.2 HDR+ (Hasinoff et al. 2016) Tiled 2D FFT Wiener Merge
- Split mosaic into **4 independent CFA planes** (`2016 × 1512` each). Tile size: **`16×16`** (stride `8`, standard; TG **`7.44 KB`** `re[16][17]/im[16][17]`) or **`32×32`** (stride `16`, dark/high-ISO; TG **`28.88 KB`** `re[32][33]/im[32][33]`). Zero bank conflicts (`gcd(17,32)=gcd(33,32)=1`)!
- **Modified raised-cosine WOLA window** (exact partition of unity `2.2e-16`!):
  $$w(x) = \tfrac{1}{2} - \tfrac{1}{2}\cos\!\left(\frac{2\pi(x + 0.5)}{n}\right), \qquad W(x,y) = w(x)w(y)$$
  Apply **`√W`** on **both** analysis and synthesis (never `W` on both — causes `44%` darkening grid!).
- **Exact Wiener shrinkage sign & factor:** Let `D_i(ω) = T_0(ω) − T_i(ω)`, `c_d = 4.0` (diff-variance scaled, equiv `c = 8` total):
  $$A_i(\omega) = \frac{|D_i(\omega)|^2}{|D_i(\omega)|^2 + c_d\,\sigma^2_{0,i}(\omega)}, \qquad \tilde{T}_0(\omega) = \frac{T_0(\omega) + \sum_{i} w_i^{\text{exp}}(1 - A_i(\omega)) T_i(\omega)}{1 + \sum_i w_i^{\text{exp}}(1 - A_i(\omega))}$$
  `A_i → 1` on motion rejects `T_i` (`1 − A_i → 0`); `A_i → 0` on noise accepts `T_i`. Use `simd_shuffle_xor` DIF forward / DIT inverse radix-2 butterflies inside registers (`float32` mandatory!).
- **Alternative Patch-Based Deghosting (Combiner recipe):** Reference = sharpest cleanest mid-exposure; exposure-normalized Huber/Cauchy likelihood + bilateral weight propagation + hole-filling when bright clouds/water clip the reference frame.
- **Output Contract:** Planar Bayer **`r32Float` `L_out` + `r32Float` `sigma2_L` + `r16Uint` `flags`** (`116.28 MiB`, `570.6 MiB` total peak). **Route strictly `T6 → T12 → T13 → T7 → T8`!**

---

## 4. Universal Bayer Front-End: `OpcodeList2`, Demosaic & Highlight Recon (Track 12)

### 4.1 Canonical Pre-Processing Order
`BlackLevel subtract (signed!) → Bad/Hot Pixel (List1) → OpcodeList2 GainMap (ID=9) → Gr/Gb Equilibration (k_eq clamped [0.97,1.03]) → ClipMask (scaled by g_map × WB!) → {Branch A: Demosaic CamRGB | Branch B: WB → Demosaic → Highlight Recon → ColorMatrix Rec.2020 0.18}`.
- **CFA Parity:** `1× bgg4` (`BGGR`, `0x16u`), `0.5× rgg4` (`RGGB`, `0x94u`). `ActiveArea = [0, 96, 3024, 4128]` has even offset `96` → preserves parity; always derive `cfaLUT[(y+y0)&1][(x+x0)&1]` dynamically!

### 4.2 `OpcodeList2` (`GainMap`, ID = 9) Big-Endian Binary Layout
Header: `numOpcodes: u32BE`, then per-opcode `[opcodeID: u32BE, specVer: 4×u8, flags: u32BE, paramSize: u32BE]`. Unknown IDs (incl. DNG 1.7+) **MUST skip `16 + paramSize` bytes safely** (`ID 1` `WarpRectilinear`, `ID 3` `FixVignetteRadial`, `ID 5` `FixBadPixelsList`, `ID 14` `WarpRectilinear2`).
- **`GainMap` (`ID == 9`, `paramSize == 76 + 4·V·H·P`):**
  `Top, Left, Bottom, Right, Plane, Planes, RowPitch, ColPitch, MapPointsV(V), MapPointsH(H)` (`10 × u32BE`, `40 B`) + `MapSpacingV, MapSpacingH, MapOriginV, MapOriginH` (`4 × f64BE`, `32 B`) + `MapPlanes(P)` (`u32BE`, `4 B`) + `MapGain[V*H*P]` (`f32BE[]`).
- Pack `4` single-plane Bayer opcodes (or `1` `MapPlanes=4` opcode) into `rgba32Float` (`H × V`). Evaluate via **manual bilinear `read()`** (never `.sample()`!) with strength slider `s ∈ [0, 1]`: **`g_eff = pow(g_map, s)`** (`0.0` raw, `0.65` natural, `1.0` flat field).

```swift
// Minimal big-endian cursor helpers for OpcodeList2 parsing (bounds-checked!)
func readU32BE(_ data: Data, at off: inout Int) throws -> UInt32 {
    guard off + 4 <= data.count else { throw DNGOpcodeParseError.truncated(offset: off, needed: 4, available: data.count) }
    defer { off += 4 }
    return (UInt32(data[off]) << 24) | (UInt32(data[off+1]) << 16) | (UInt32(data[off+2]) << 8) | UInt32(data[off+3])
}
func readF64BE(_ data: Data, at off: inout Int) throws -> Double {
    guard off + 8 <= data.count else { throw DNGOpcodeParseError.truncated(offset: off, needed: 8, available: data.count) }
    defer { off += 8 }
    let u = (UInt64(data[off]) << 56) | (UInt64(data[off+1]) << 48) | (UInt64(data[off+2]) << 40) | (UInt64(data[off+3]) << 32)
          | (UInt64(data[off+4]) << 24) | (UInt64(data[off+5]) << 16) | (UInt64(data[off+6]) << 8)  |  UInt64(data[off+7])
    return Double(bitPattern: u)
}
func readF32BE(_ data: Data, at off: inout Int) throws -> Float {
    Float(bitPattern: try readU32BE(data, at: &off))
}
// Validate paramSize == 76 + 4 * V * H * P; clamp tap coords to [0, H-1] x [0, V-1] (DNG edge replicate).
```

### 4.3 Demosaicing Comparison (All `read()`-Only, Selectable in Combiner)

| Algorithm | Apron | A16 `12 MP` Time | Quality / Use Case |
|---|---:|---:|---|
| **Hamilton-Adams (1997)** | `2 px` | `2.2–3.8 ms` | Fast live preview / low zipper |
| **Malvar-He-Cutler (2004)** | `2 px` | `3.5–5.5 ms` | Balanced speed, 4 exact `5×5` `/8` & `/16` kernels |
| **MLRI (Kiku 2013/14) + GBTF** | `6 px`/pass, **`10 px` fused** | `18–32 ms` | **Default HDR/archival** — minimal zipper/moiré |

**Exact Malvar-He-Cutler `5×5` Numerators** (divide by **`8`**: verify every sum = `8`!):
- `G at R/B`: `[0,0,-1,0,0; 0,0,2,0,0; -1,2,4,2,-1; 0,0,2,0,0; 0,0,-1,0,0] / 8`
- `R at G (R-row, B-col)`: `[0,0,0.5,0,0; 0,-1,0,-1,0; -1,4,5,4,-1; 0,-1,0,-1,0; 0,0,0.5,0,0] / 8` *(use `×2 / 16` integers!)*
- `R at G (B-row, R-col)`: transpose of above `/ 8` (`×2 / 16` integers!)
- `R at B` (symmetric `B at R`): `[0,0,-1.5,0,0; 0,2,0,2,0; -1.5,0,6,0,-1.5; 0,2,0,2,0; 0,0,-1.5,0,0] / 8` (`×2 / 16` integers!)

  - **MLRI (Kiku 2013/14) Workflow:** Compute directional tentative greens `(G_H, G_V)` via 1D Guided Filter on residual `R - Ř_G` minimizing Laplacian energy → interpolate color differences `R - G_H`, `R - G_V` → blend via inverse directional gradient energy weights (GBTF fusion). Runs `18–32 ms` @ 12 MP on A16.
  - **T12 Clip-Mask Multi-Frame Note:** `e_ref / e_min` uses the **shortest** valid exposure ratio!

### 4.4 3-Tier Highlight Reconstruction (`0.855 / 0.893` Clip Physics)
1. **Post-GainMap & Post-WB Clip Detection:** Effective per-channel ceiling `τ_i(x) = τ_phys_norm · wb_i · g_map_i(x) · (e_ref / e_min)` (**CRITICAL:** multi-frame ceiling uses **`e_ref / e_min` — SHORTEST exposure**, NEVER longest!). Without scaling by `wb_i · g_map_i`, white sky clips `G` before `R/B` (`wb ≈ 1.9, 1.0, 1.6`) turning highlights magenta!
2. **Tier 2 (1–2 ch clipped, or `FLAG_PARTIAL_CLIP`):** Recover clipped channel ratios / smooth chroma desaturation in Oklab/LCh toward unclipped neighborhood luminance.
3. **Tier 3 (3-ch clipped or `FLAG_ALL_CLIPPED`):** Smooth neutral white radial rolloff in scene-linear space via 1/4-res `read_write` pyramid (no pink sun core!).

---

## 5. Pass B Order: Chroma NR, GAT, Damped RL & Tone Mapping (Tracks 13 & 7)

**Mandatory Pass B Sequence:** `B1 (T13 Oklab Chroma NR + opt GAT) → B2 (T13 Damped RL + 3×3 Clamp, LINEAR Y_lin) → B3 (T7 splitLevel=3 Local Lap / Mertens / WGIF + AgX / Oklab P3 Gamut Map)`.
- **Apron (`T = 1024`):** T13 `48 px` default (`47 px` exact: `4 GF + 1 L_edge + 2 JB + 30 S=4 + 2 d_s + 8 RL`), `64 px` max (`54 px` exact), `32 px` fast Natural. Combined Pass B w/ T7 `splitLevel=3` (`32 px`): **`a_B = 80 px`** (`P = 1184`). Boundary: **`reflect101` mirror**, never zero-pad!

### 5.1 Track 13 — Pure-Math Denoising & Optical Deconvolution (Zero AI / Zero Plastic Skin)
- **Odd-toe Oklab** (avoids `cbrt` Jacobian `33×–718×` blowup on dark shadows!): `oddToeCbrt(x) = |x| ≥ 1e-3 ? copysign(|x|^(1/3), x) : 100·x`. Propagate Jacobian per-channel `σ_a², σ_b²` (`7.9×` M2 skew!).
- **Chroma-Only NR (leaves 100% fine luma grain intact!):** True 2D `5×5` joint bilateral (`r=2`) + `S=3–4` scale **B3-spline à-trous wavelet** (`h = [1, 4, 6, 4, 1]/16`, hole step `2^s`) with tile-local BayesShrink threshold driven by `sigma2_L` (kills wide purple/green blotches on `0.5×` ISO `1700+` and `1×` ISO `3200–7840`!).
- **Optional Light Luminance Shaping:** Generalized Anscombe Transform (`a, b` scaled by `1/N_eff` for merged HDR!):
  $$f(y) = \frac{2}{a}\sqrt{\max(ay + \tfrac{3}{8}a^2 + b, 0)}$$
  After a light guided filter (radius 2) or 5×5 NLM, apply the Mäkitalo–Foi 2013 exact unbiased inverse (EUI). For the effective shot and read noise coefficients at the current stack depth, tabulate the monotone expectation of the generalized Anscombe transform under the Poisson–Gaussian model as a function of clean intensity. Invert that expectation numerically. Include the zero-photon expectation and exclude samples at or above the calibrated clip ceiling before filtering.
  Store 256 uniformly spaced transformed-domain inverse values in a 256×1 `r32Float` LUT (1 KiB per active noise model). Rebuild on model change. Use two integer `read()` taps and linear interpolation. Test near-black bias against quadrature including zero photons and verify the high-end domain. A floor at the transform of zero input biases this estimator.
  Blend back `α_grain ∈ [0.15, 0.35]` so skin pores never turn waxy.
- **Damped Richardson-Lucy (White 1994) strictly on `Y_lin`:** `1–2` iterations, `σ_PSF ≈ 0.55–0.85 px` Gaussian/Moffat (`5-tap` / `7-tap` separable), **skip when `sigma2_L == BIG_VAR` or local SNR `< th` or Astro mode**, clamp output strictly to local `[min_3×3(Y_in), max_3×3(Y_in)]` (zero Gibbs ringing halos!).

### 5.2 Track 7 — Halo-Free Tone Mapping + AgX + Oklab Gamut Map
- **Input:** `rgba32Float` Rec.2020 `0.18`-anchored; log domain `ℓ = log2(max(Y, ε_Y) / 0.18)`.
- **Recipe A (Default) — Fast Local Laplacian Pyramids (`K = 12`, streaming `O(1)` RAM):**
  - Reduce: separable `[1, 4, 6, 4, 1]/16` via `read()`. Expand: even `(1,6,1)/8`, odd `(1,1)/2`.
  - Remapping function (`τ = 0.15` cubic smoothstep blend near `|i-g| = σ_r`):
    $$r(i; g) = \begin{cases} g + \operatorname{sign}(i-g)\,\sigma_r (|i-g|/\sigma_r)^\alpha, & |i-g| \le \sigma_r \\ g + \operatorname{sign}(i-g)\,(\beta(|i-g|-\sigma_r)+\sigma_r), & |i-g| > \sigma_r \end{cases}$$
  - Presets: **Natural** `(α=0.85, β=0.42, σ_r=2.00 EV, β_base=0.65, K=12)` · **Balanced** `(0.65, 0.30, 1.50, 0.55, 12)` · **Deep-Detail** `(0.45, 0.22, 1.20, 0.48, 16; gate α≥1.0 if σ_log²>0.04)`.
  - Tiling: **Track 10 `splitLevel = 3`** (`32 px` T7 apron, global `1/8` base); standalone `J_tile = 8` (`2048²` core + **`512 px`** apron, `128`-aligned origin).

```metal
// Paris et al. (2011) remapping in EV domain with C1 cubic blend near |i - g| = sigmaR
inline float llfRemapEV(float iEV, float gEV, constant LRLLFParams& p) {
    float d = iEV - gEV;
    float ad = fabs(d);
    float sgn = (d >= 0.0f) ? 1.0f : -1.0f;
    float fd = p.sigmaR * pow(max(ad / max(p.sigmaR, 1e-4f), 0.0f), p.alpha);
    float fe = p.beta * (ad - p.sigmaR) + p.sigmaR;
    float t0 = p.sigmaR * (1.0f - p.tau);
    float t1 = p.sigmaR * (1.0f + p.tau);
    float w = smoothstep(t0, t1, ad);
    return gEV + sgn * mix(fd, fe, w);
}
```
- **Recipe B — Mertens Multi-Scale Exposure Fusion (`N = 7` virtual exposures, 2-pass streaming):** contrast + saturation + well-exposedness (`μ=0.5, σ=0.2`), `536.5 MB` @ 12 MP.
- **Recipe C — Weighted Guided Image Filter (3-band):** factored global scalar `ρ`, zero summed-area-table cancellation, `487.7 MB` @ 12 MP.
- **AgX Display Transform (Blender 4.0 Verified, column-major MSL = transpose of row-major math!):**
  - Log2 EV window: `[-12.4739312, +4.0260688]` → 6th-order polynomial: `15.5 x⁶ − 40.14 x⁵ + 31.96 x⁴ − 6.868 x³ + 0.4298 x² + 0.1191 x − 0.00232`.
  - Look CDL in AgX Base: **AgX-Natural** `power=1.18, sat=1.22` · **Punchy** `1.35, 1.38` · **Neutral** `1.00, 1.05`; luma `(0.2627002, 0.6779981, 0.0593017)`.
  - Row-major matrices (`mIn2020`, `mInP3`, `mOutP3`):
    - `mIn2020`: `[0.85662715, 0.09512124, 0.04825161; 0.13731897, 0.76124199, 0.10143904; 0.11189821, 0.07679942, 0.81130237]`
    - `mInP3`: `[0.65004666, 0.26055623, 0.08939712; 0.13821494, 0.74597705, 0.11580801; 0.08688372, 0.10883095, 0.80428533]`
    - `mOutP3`: `[1.67329535, -0.56927626, -0.10401909; -0.28801743, 1.46727504, -0.17925761; -0.14178664, -0.13704601, 1.27883265]`
  - Outset → Linear Display P3: `pow(max(mOutP3 * v, 0), 2.2)`.
- **Verified Oklab Matrices (Ottosson, `M1 * M1⁻¹` err `2.39e-9`):**
  - `M1`: `[0.8189330101, 0.3618667424, -0.1288597137; 0.0329845436, 0.9293118715, 0.0361456387; 0.0482003018, 0.2643662691, 0.6338517070]`
  - **`M1⁻¹`:** `[1.22701385, -0.55779998, 0.28125615; -0.04058018, 1.11225687, -0.07167668; -0.07638128, -0.42148198, 1.58616322]` *(NOTE: `[2,2] = 1.58616322`!)*
  - `M2`: `[0.2104542553, 0.7936177850, -0.0040720468; 1.9779984951, -2.4285922050, 0.4505937099; 0.0259040371, 0.7827717662, -0.8086757660]`
  - `M_P3_to_LMS`: `[0.4813798544, 0.4621183697, 0.0565017758; 0.2288319449, 0.6532168128, 0.1179512422; 0.0839457557, 0.2241652689, 0.6918889754]`
  - `M_LMS_to_P3`: `[3.1277689867, -2.2571357955, 0.1293668086; -1.0910090474, 2.4133317583, -0.3223227107; -0.0260108132, -0.5080413257, 1.5340521389]`
- **Shadow Toe Anchoring:** Couple black-point toe to `sigma2_L` from Track 6 so ultra-noisy shadows stay gracefully dense rather than milky! Emit **`Display P3 1.0`-diffuse-white linear SDR + `edrLinearBranch` (`rgba16Float`) → Track 8**.

---

## 6. Optical ISO 21496-1 / Apple EDR HDR Gain Map (Track 8)

- **48 MP ISP**. Preserve or crop only a validated ISO map on opt-in. Check delivered dimensions, crop projection, orientation, headroom and final item associations.
- **Path 2 (Synthesized ISO 21496-1 Gain Map):**
  - Target `G_log2 = log2((I_HDR + k_HDR) / (I_SDR + k_SDR))`, **`k_SDR = k_HDR = 1/64`** (`0.015625` — **never `0`**, prevents near-black noise blowing up to neon glow!).
  - Use P3 luma weights (0.2289746, 0.6917385, 0.0792869) for a shared gain that preserves hue. Build 14 gates on scene luminance above unity, protects linear SDR shadows through 0.25 and accepts alternate headroom ≥ 0.15 EV.
  - Soft-knee $C^1$ power-rational HDR curve mapping 20–24 stops into display headroom (`altHeadroom ≈ 2.3–3.3 EV`, i.e. `5×–10×` on 1600–2000 nit OLED).
  - Half-res (`2016×1512` @ 12 MP; 1/4-res `2880×2160` @ 100 MP, `4032×3024`/`4096×3072` @ 200 MP) edge-aware `O(N)` guided filter → prevents bright-sky halos bleeding onto dark silhouettes!
- **Byte-Exact Big-Endian `tmap` Payload (`62 B` 1-ch / `142 B` 3-ch; bare `61 / 141 B`):**
  `[0] tmap_version:u8=0` · `[1..2] minVer:u16=0` · `[3..4] writerVer:u16=0` · `[5] flags:u8` (`0x80` multi-ch, `0x40` useBaseCS, low 6 bits **0**) · `[6..13] baseHeadroom u32/u32` (`0/1`) · `[14..21] altHeadroom u32/u32` (`round(h*65536)/65536`) · per-channel `40 B`: `min i32/u32`, `max i32/u32`, `gamma u32/u32 (>0)`, `baseOffset i32/u32 (≥0)`, `altOffset i32/u32 (≥0)`. *(Golden hex bytes in `TestVectors.json`!)*
  *(JPEG `APP2`: `0xFFE2` + `len` + `"urn:iso:std:iso:ts:21496:-1\0"` [28 B] + bare payload = `93 / 173 B`.)*
- **Live EDR Preview:** `CAMetalLayer.wantsExtendedDynamicRangeContent = true`, `colorspace = .extendedLinearDisplayP3`, `.rgba16Float`, `≤ 4×` viewfinder cap + asymmetric slew limiter (prevents brightness jumps when `potentialEDRHeadroom` drops thermally).
- **Container check**. The measured iOS profile assigns essential `colr` properties to the SDR grid (P3 ICC), `tmap` (`nclx 12,16,6,1`) and gain grid (`nclx 2,2,2,1`). Verify `iref/dimg` order [base, gain], map dimensions and `iloc` before reading the versioned payload.

---

## 7. Streaming Tiled 16-Bit Linear DNG 1.4 Writer (Track 11-A)

Zero-dependency Swift 6 classic little-endian TIFF (`"II"`, `0x002A`; `BigTIFF` gate `> 3.90 GiB` — `200 MP` uncomp `16-bit × 3` = **`1.125 GiB`**, `float32` = **`2.250 GiB`**, both fit classic 32-bit TIFF!).

- **Streaming Algorithm (`< 131.4 MiB` peak RAM):** Reserve Header + strictly ascending-sorted `IFD0` (small JPEG/TIFF preview so Photos opens instantaneously!) + `SubIFD[0]` (full tiled RAW) + placeholder `TileOffsets`/`TileByteCounts` → `pwrite` `512×512` tiles sequentially (`F_NOCACHE`) → seek back to patch offsets/counts → `fsync`. Save via `PHAssetCreationRequest.addResource(with: .photo, fileURL: url, options:)` with **`shouldMoveFile = true`** (zero APFS duplicate!).
- **Mandatory Tag Table (Sorted Strictly Ascending by Tag ID!):**

| Tag ID (Hex) | Name | IFD | Type (Count) | Value / Critical Rule |
|---:|---|---|---|---|
| `254` (`0x00FE`) | `NewSubfileType` | IFD0/Sub0 | `LONG` (1) | `1` preview / `0` full raw |
| `256 / 257` | `ImageWidth / Length` | Sub0 | `LONG` (1) | Canonical grid dims |
| `258` | `BitsPerSample` | Sub0 | `SHORT` (3) | `[16, 16, 16]` (or `[32, 32, 32]` float32 pro opt) |
| `259` | `Compression` | Sub0 | `SHORT` (1) | `1` uncomp (default, 100% compat) or `8` Deflate (`libz` RFC 1950!) |
| `262` | `PhotometricInterpretation` | Sub0 | `SHORT` (1) | **`34892`** (`LinearRaw`) |
| `274 / 277 / 284` | `Orientation / SPP / Planar` | Sub0 | `SHORT` (1) | `1` (baked!) / `3` / `1` (chunky) |
| `317` | `Predictor` | Sub0 | `SHORT` (1) | Only if `Compression=8`: `2` (16b int) or `3` (float32) |
| `322 / 323` | `TileWidth / TileLength` | Sub0 | `LONG` (1) | **`512 / 512`** (must be multiple of 16!) |
| `324 / 325` | `TileOffsets / ByteCounts` | Sub0 | `LONG` (N) | Patched after streaming writes |
| `330` | `SubIFDs` | IFD0 | `LONG` (1) | Offset to `SubIFD[0]` |
| `34665 / 34853` | `ExifIFD / GPSInfoIFD` | IFD0 | `LONG` (1) | Optional SubIFDs |
| `50706 / 50707` | `DNGVersion / Backward` | IFD0 | `BYTE` (4) | `[1, 4, 0, 0]` / `[1, 4, 0, 0]` |
| `50708` | `UniqueCameraModel` | IFD0 | `ASCII` | `"Apple iPhone 15 Plus"` |
| `50713 / 50714` | `BlackLevelRepeatDim / BL` | Sub0 | `SHORT`/`RAT` | Merged: `[1,1]`, `[0,0,0]` · Raw: `528` |
| `50717` | `WhiteLevel` | Sub0 | `LONG` (3) | Merged: `[65535,65535,65535]` · Raw: `4095` |
| `50718..50720` | `DefaultScale/CropOrigin/Size` | Sub0 | `RAT` (2) | Active area crop |
| `50721 / 50722` | `ColorMatrix1 / 2` | IFD0 | `SRATIONAL` (9) | Copy from source Apple DNG (**Contract A ONLY!**) |
| `50728` | `AsShotNeutral` | IFD0 | `RATIONAL` (3) | Un-WB'd camera-native multipliers |
| **`50730`** | `BaselineExposure` | IFD0 | **`SRATIONAL`** (1) | Signed EV exposure offset |
| **`50734`** | `LinearResponseLimit` | Sub0 | `RATIONAL` (1) | **`0.855` (1×) / `0.893` (0.5×)** *(NOT `50712`!)* |
| `50778 / 50779` | `CalibrationIlluminant1 / 2` | IFD0 | `SHORT` (1) | `17` (StdA) / `21` (D65) |
| `50829` | `ActiveArea` | Sub0 | `LONG` (4) | `[0, 0, H, W]` for linearized output |
| `50964 / 50965` | `ForwardMatrix1 / 2` | IFD0 | `SRATIONAL` (9) | Copy from source DNG (Contract A) |
| **`51009`** (`0xC741`) | `OpcodeList2` | Sub0 | `UNDEFINED` | Big-endian; **OMIT if `gainMapApplied`!** |
| **`51022`** (`0xC74E`) | `OpcodeList3` | Sub0 | `UNDEFINED` | Big-endian; **OMIT if `warpApplied`!** *(NOT `51010`!)* |
| `51041` (`0xC761`) | `NoiseProfile` | Sub0 | `DOUBLE` (6) | `[S_R,O_R,S_G,O_G,S_B,O_B] / N_eff` |

---

## 8. Swift 6 Module Breakdown & Unit Tests

- `Sources/HDR/ChainedBurstCoordinator.swift` — `⌈N/8⌉` bracketing, `B0` spine, lock management, `isLensStabilizationEnabled`.
- `Sources/HDR/RawStackStore.swift` — `.lrawstack` bundle, `F_NOCACHE` `pwrite`, `mmap`, `RECOVERY.log`, recipe DAG cache.
- `Sources/HDR/ExposureMeterSolver.swift` — `meterViewfinderKernel`, `-4 EV` probe, ladder presets, virtual `1.0 s` stops.
- `Sources/HDR/RadianceMerger.swift` — Granados 2-pass BLUE + `16×16`/`32×32` threadgroup DIF/DIT 2D FFT Wiener + patch deghosting.
- `Sources/Optics/BayerFrontEnd.swift` — `OpcodeList2` BE parser, `GainMap`, HA/MHC/MLRI, 3-tier HR, `{gainMapApplied, warpApplied, wbApplied}`.
- `Sources/Optics/PerceptualDenoiseDeconv.swift` — Odd-toe Oklab chroma NR, à-trous wavelet, GAT/MF2013, damped RL + `3×3` clamp.
- `Sources/Tone/ToneMapper.swift` — `splitLevel=3` Fast Local Laplacian / Mertens / WGIF, AgX, Oklab P3 gamut map.
- `Sources/HDR/GainMapSynthesizer.swift` — Path 1 crop/preserve, Path 2 ISO 21496-1 `tmap` (`62/142 B`), live EDR preview.
- `Sources/Export/LinearDNGWriter.swift` — Streaming `512×512` tiled DNG 1.4 writer (`shouldMoveFile = true`).
- `Tests/Phase3VectorTests.swift` — Asserts `TestVectors.json` `phase3` (clip ceilings, Hermite taper, `BLUE 68.0 vs 52.01 / +2.33 dB`, Wiener `c_d=4`, `M1⁻¹[2,2]=1.58616322`, AgX, LLF remap, exact `62/142 B` `tmap` hex, GainMap bilinear).
