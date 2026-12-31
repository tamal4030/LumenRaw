# Phase 4 Implementation Handbook — `ULTRA HD` (`48/100/200 MP`) MFSR, Tiled OOC & HEIF `grid`

Distilled from Tracks 9, 10, and 11 (HEIF `grid`). Read alongside `01_CORE_CONTRACTS.md`, `SharedABI/LumenRawABI.h`, and `Verification/TestVectors.json` (`phase4`).

---

## 1. Output Scales, Nyquist & Airy-Disk Optical Limits (Track 9)

Active Bayer input on both lenses = **`4032 × 3024` (`12.19 MP`)** (`0.5×` after `ActiveArea = [0, 96, 3024, 4128]`).

| Preset | Scale | Output Grid | Megapixels | Rec. Frames `N` | `1× f/1.6` Optical MTF Status | `0.5× f/2.4` Optical MTF Status |
|---|---|---|---:|---:|---|---|
| **`48 MP`** | `2.000×` | **`8064 × 6048`** | `48.77 MP` | `12–16` | Resolves real detail (`~45.8%` MTF) | Oversampled (`f/2.4` Airy diffraction!) |
| **`100 MP`** | `2.857×` | **`11520 × 8640`** *(mod 64 canonical)* | `99.53 MP` | `20–24` | Partial gain (`~25.6%` MTF, crisp edges) | Smooth oversample (`+0.03` `k_detail` floor!) |
| **`200 MP` (`4×`)** | `4.000×` | **`16128 × 12096`** *(exact 4.0×)* | `195.08 MP` | `28–32` | Near diffraction cap (`~4.9%` / `0%` R) | Smooth oversample |
| **`200 MP` (tile)** | `4.0635×` | **`16384 × 12288`** *(max edge!)* | `201.33 MP` | `28–32` | Same; **hits `16,384 px` edge hard cap!** | Smooth oversample |

*(Optional `512`-tile-aligned `100 MP` variant: `11584 × 8688` = `391` tiles, `1.84%` edge waste vs `12.52%` @ `1024`.)*
- **Why direct-from-Bayer MFSR:** Skips demosaic low-pass blur; `2×2` quad gives `0.5` G / `0.25` R,B samples per Bayer site per frame, so `N = 16–32` frames with good sub-pixel shift entropy fill the full target RGB grid directly.

---

## 2. Direct-From-Bayer Wronski MFSR (Wronski et al. 2019 + IPOL 2023 Errata)

### 2.1 Coarse-to-Fine Sub-Pixel Bayer Alignment
1. Build half-res **`2016 × 1512` `L0` quad proxy** (`0.25*(R + G1 + G2 + B)`) — completely immune to Bayer zippering/aliasing! Build binomial pyramid `L1` (`1008×756`), `L2` (`504×378`), `L3` (`252×189`).
2. Score sharpest reference frame on `L1` via `simd_sum` Laplacian energy (`mfsr_score_ref_sharpness`).
3. Initialize alignment from **Track 3 gyro homography `H_{0→n}`** (`LrawGyroSample` `96 B`, `ptsOffset` added once!).
4. Run coarse block match on `L3→L1` + **Inverse Compositional LK (ICA)** refinement on `L0` (`252 × 189` tile flow, `rg16Float`, target **`< 0.05` Bayer px** precision).
5. Always preserve **source frame CFA parity** (`0x16u` `bgg4` / `0x94u` `rgg4`) at warped source coordinate `(i_x, i_y)` — never reference parity!

### 2.2 Local Structure Tensor & Errata-Corrected Wronski Equations
From reference `L0` gradients, smooth `J = G_σ * (∇I ∇Iᵀ)`:
$$\Delta = \sqrt{(J_{xx} - J_{yy})^2 + 4J_{xy}^2},\quad \lambda_1 = \tfrac{1}{2}(J_{xx}+J_{yy}+\Delta),\quad \lambda_2 = \max(0, \tfrac{1}{2}(J_{xx}+J_{yy}-\Delta))$$
- Dominant gradient eigenvector **`e1`** (across edge, pairs with **small** `σ1`!) and orthogonal tangent **`e2`** (along edge, pairs with **large** `σ2`!).
- **Normalized Anisotropy Fix (prevents `4×` corner needle distortion!):**
  $$\alpha = \frac{\sqrt{\lambda_1} - \sqrt{\lambda_2}}{\sqrt{\lambda_1} + \sqrt{\lambda_2} + \epsilon} \in [0, 1],\qquad A = 1 + \alpha \in [1, 2]$$
- **Dimensionally Consistent Denoising Strength `D`:**
  $$D = \operatorname{clamp}\!\left(1 - \frac{\sqrt{\lambda_1} - D_{\text{th}}}{D_{\text{tr}}},\; 0,\; 1\right)$$
- **Anisotropic Standard Deviations (`input Bayer px`):**
  $$\hat{\sigma}_1 = \frac{k_{\text{detail}}}{1 + (k_{\text{shrink}} - 1)\alpha},\qquad \hat{\sigma}_2 = k_{\text{detail}}\,(1 + (k_{\text{stretch}} - 1)\alpha)$$
  $$\sigma_1 = (1-D)\hat{\sigma}_1 + D\,k_{\text{detail}} k_{\text{denoise}},\qquad \sigma_2 = (1-D)\hat{\sigma}_2 + D\,k_{\text{detail}} k_{\text{denoise}},\qquad k_1 = \sigma_1^2,\; k_2 = \sigma_2^2$$
- **Inverse Covariance (`Ω⁻¹ = [a, b; b, c]`):** `a = e1x²/k1 + e2x²/k2`, `b = e1x*e1y/k1 + e2x*e2y/k2`, `c = e1y²/k1 + e2y²/k2` (clamp `σ1 ≥ 0.10`, store in `rgba16Float` — `max a ≈ 100.0`).
- **R/B Lattice Floor:** Clamp `σ1 ≥ 0.22` for R/B (prevents speckles on diagonal edges); bump `k_detail` floor `+0.03` on `0.5×` (`f/2.4` Airy `σ = 0.554 µm`).

| Scale | ISO Tier (`1×` / `0.5×`) | `N` | `k_detail` | `k_denoise` | `k_stretch` | `k_shrink` | `D_th` | `D_tr` | Corner `σ` | Edge `(σ1, σ2)` | Flat `σ` |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|
| **`48 MP`** | Low (`35–100` / `18–64`) | `16` | `0.25` | `3.0` | `4.0` | `2.0` | `0.001` | `0.006` | `0.250` | `(0.125, 1.000)` | `0.750` |
| **`48 MP`** | Mid (`200–800` / `100–400`) | `16` | `0.28` | `3.8` | `4.0` | `2.0` | `0.004` | `0.011` | `0.280` | `(0.140, 1.120)` | `1.064` |
| **`48 MP`** | High (`1600–7840` / `800–1728`) | `16–24` | `0.33` | `5.0` | `4.0` | `2.0` | `0.010` | `0.020` | `0.330` | `(0.165, 1.320)` | `1.650` |
| **`100 MP`** | Low / Mid / High | `24–32` | `0.22 / 0.26 / 0.31` | `3.2 / 4.0 / 5.0` | `4.0 / 3.8 / 3.8` | `2.0 / 1.9 / 1.9` | `0.001 / 0.004 / 0.010` | `0.006 / 0.012 / 0.020` | `0.22 / 0.26 / 0.31` | — | `0.70 / 1.04 / 1.55` |
| **`200 MP`** | Low / Mid / High | `32` | `0.20 / 0.25 / 0.30` | `3.5 / 4.2 / 5.0` | `3.5` | `1.8` | `0.001 / 0.005 / 0.010` | `0.006 / 0.013 / 0.020` | `0.20 / 0.25 / 0.30` | — | `0.70 / 1.05 / 1.50` |

### 2.3 Zero-Atomic Gather Splatting on Apple8 (`mfsr_gather_splat_chunk`)
- **Gather (NOT scatter!):** Zero global `float32` atomics, 100% deterministic, trivial in-register hole fallback, coalesced writes, candidate Bayer ROI fits in 32 KB threadgroup memory!
- **Canonical Pre- vs. Post-Splat Order:**
  - **Pre-splat:** `BlackLevel sub (signed!) → BadPx mask → OpcodeList2 GainMap → Gr/Gb equilibration → Highlight clip mask (0.855 / 0.893 Hermite taper)`.
  - **Gather splat:** `num[3], den[3]` in `rgba32Float` (`read_write` tier 2), **`R_supp = 2.0` (`5×5`)** default (`2.5–3.0` high ISO), early reject `q = a·dx² + 2b·dx·dy + c·dy² > 12.0`, single SFU **`exp2(-0.72134752f * q)`**! **Batch 4–8 frames/pass**!
  - **Post-splat:** White balance + Track 12 Highlight Recon → emit **CamRGB + `{gainMapApplied: true, warpApplied: true, wbApplied: false, greenEqApplied: true}`** → Track 11-A DNG16 **OR** convert to Rec.2020 `0.18`-anchored → Track 10 Pass B (`B1→B2→B3`).
- **3-Tier Hole Handling (`200 MP` zero-NaN guarantee):** If `den[c] < w_min` (`0.05` G / `0.025` R,B): Tier 1 isotropic inflation (`R_fb = 3.0`, `σ_fb = 0.85` G / `1.25` R,B, accepted frames `R_n ≥ 0.25`); Tier 2 ref-frame-only including clipped samples (`σ_fb = 1.0 / 1.5`, `!isfinite` guard).

```metal
// Reference gather kernel signature (supports32BitFloatFiltering == false safe!)
inline float readBilinearR_arr(texture2d_array<float, access::read> tex, uint slice, float2 uv, int2 sz) {
    float2 p = clamp(uv, float2(0.0f), float2(sz - 1));
    int2 i0 = int2(floor(p));
    int2 i1 = min(i0 + 1, sz - 1);
    float2 f = p - float2(i0);
    return mix(
        mix(tex.read(uint2(i0.x, i0.y), slice).x, tex.read(uint2(i1.x, i0.y), slice).x, f.x),
        mix(tex.read(uint2(i0.x, i1.y), slice).x, tex.read(uint2(i1.x, i1.y), slice).x, f.x),
        f.y
    );
}

kernel void mfsr_gather_splat_chunk(
    texture2d_array<float, access::read>  bayerCorrROI [[texture(0)]], // r32F: BL-sub, GainMap, Gr/Gb
    texture2d_array<uint,  access::read>  bayerMaskROI [[texture(1)]], // r8U: 0=bad/clip, 1..255=Hermite
    texture2d<float, access::read>        omegaInvTex  [[texture(2)]], // rgba16F: (a,b,c,sigmaMax) on L0
    texture2d_array<float, access::read>  flowTex      [[texture(3)]], // rg16F: Bayer-px residual flow
    texture2d_array<float, access::read>  robTex       [[texture(4)]], // r16F: eroded R_hat in [0,1]
    texture2d<float, access::read_write>  accumNum     [[texture(5)]], // rgba32F: (sumR,sumG,sumB,clipSum)
    texture2d<float, access::read_write>  accumDen     [[texture(6)]], // rgba32F: (denR,denG,denB,validN)
    constant LRMFSRGatherUniforms&        u            [[buffer(0)]],
    uint2 tid [[thread_position_in_grid]]);
// Per-tap ellipse reject: float q = a*dx*dx + 2.0f*b*dx*dy + c*dy*dy; if (q > 12.0f) continue;
// Single SFU weight: float w = exp2(-0.72134752f * q) * m_valid * R_hat;
```

### 2.4 Per-Frame Robustness Masking (Wronski §5 — Do NOT Swap `s1`/`s2`!)
- Compute reference and aligned 3×3 RGB means on the L0 quad grid. Use `d² = ‖μ₀ − μₙ‖²`. Predict per-channel noise at the local means from NoiseProfile, with half variance for two averaged green sites. Propagate the weights of both means into `σ²_noise`.
- Compute `var_local` as the trace of the reference 3×3 sample covariance minus its expected sensor noise trace, floored at zero. Use `σ²_eff = max(ε, σ²_noise + α_aliased · var_local + (0.10 · ‖∇μ₀‖)²)`. Calibrate the dimensionless alias tolerance on near-Nyquist bars, flat fields and moving edges. Propagate independent post-merge variance per channel as `Σ(wᵢ² σᵢ²)/(Σwᵢ)²` using the final masked weights.
- Motion strength `M = sqrt((max v_x − min v_x)² + (max v_y − min v_y)²)` over `3×3` tiles:
  $$s = \begin{cases} s_1 = 2.0 & \text{if } M > 0.8\text{ px (strict ghost reject)} \\ s_2 = 12.0 & \text{if } M \le 0.8\text{ px (lenient static SNR)} \end{cases},\qquad R_n = \operatorname{clamp}\!\big(s\,e^{-d^2/\sigma_{\text{eff}}^2} - 0.12,\; 0,\; 1\big)$$
- Erode with **`3×3` min-filter** default (`5×5` min-filter if `mean(M) > 1.2 px` → requires `a_A = 48 px`!). `R_0 ≡ 1.0`.

---

## 3. Tiled Out-of-Core Engine (`200 MP` in `1,044.0 MiB` — Track 10)

### 3.1 Decoupled Pass A / Pass B Architecture & Exact Aprons

Tile **every** resolution starting at 48 MP. At 8064 × 6048 the numerator and denominator alone occupy 1,488.375 MiB at 32 bytes per pixel, exceeding the 1,450 MiB process cap. Keep both accumulators tile-local and stream the resolved interiors.
- **Why decoupled:** A naive full-frame `16384×12288` `rgba32Float` plane = `3.22 GB` (instant jetsam!). Decoupling writes compact `.lrawtmp` (`rgba16Float` EV-anchored + `r32Float` variance) using `F_NOCACHE` `pread`/`pwrite` (**never dirty `mmap`**, which inflates `phys_footprint`!).
- **Pass A (T9 MFSR):** `T = 1024`, **`a_A = 40 px`** (`P_A = 1104`, `10` Bayer px @ `4×`; **`48 px`** w/ `5×5` min-filter, `P_A = 1120`) + inline exact `1/8` global base (`2048×1536` @ 200 MP).
- **Pass B (`B1→B2→B3`):** `T = 1024`, **`a_B = 80 px`** (`P = 1184`: `48 px` T13 + `32 px` T7 `splitLevel = 3`, `η = 1.337`).
  - **Mandatory Pass B Order:** **`B1` (T13 Oklab chroma NR + opt GAT) → `B2` (T13 linear `Y_lin` damped RL + 3×3 clamp) → `B3` (T7 `splitLevel = 3` Local Lap + AgX/Oklab P3)**.
  - Global `l = 3..9` pass runs once over the `1/8` base (`~24 MiB`), eliminating **all** tile seams at 200 MP!
  - Inner `1024 × 1024` output splits directly into **`2 × 2` `512 × 512` sub-tiles** for Track 11 DNG / HEIF encoding!
- **Fallback (`avail < 800 MB`):** `T = 512` (`P = 672`, `a_B = 80`), heap drops `108 → 32 MiB`, total peak **`784.0 MiB` (`822.1 MB`)**.

### 3.2 Exact `108.00 MiB` (`113,246,208 B`) `MTLHeap` Slot Layout (`T = 1024`)
Both `Heap[0]` and `Heap[1]` are `MTLHeapType.placement` + `MTLHazardTrackingMode.untracked` (`16,384 B` aligned). **Zero `makeAliasable()` calls** — synchronize every reuse explicitly with `MTLFence` (intra-CB) / `MTLSharedEvent` (inter-CB)!

| Slot | Pass B Aliasing (`P = 1184`) | Format | Offset | Aligned Size | End |
|---|---|---|---:|---:|---:|
| `S0` | `B1→B2: rgb_in` → fence → `B3: tm_in` | `rgba32Float` | `0x00000000` | `21.39 MiB` | `21.39 MiB` |
| `S1` | `B1→B3: var_in` (`σ̂_L²`) | `r32Float` | `0x01564000` | `5.36 MiB` | `26.75 MiB` |
| `S2` | `B1: L_in` → `B2: Y_in` → `B3: logY` | `r32Float` | `0x01AC0000` | `5.36 MiB` | `32.11 MiB` |
| `S3` | `B1: L_shaped` → `B2: Y_ping` → `B3: g_pyr[0..3]` | `r32Float` | `0x0201C000` | `5.36 MiB` | `37.47 MiB` |
| `S4` | `B1: L_edge` → `B2: Y_pong` → `B3: lpyr_acc[0..2]` | `r32Float` | `0x02578000` | `5.36 MiB` | `42.83 MiB` |
| `S5` | `B1: chr_ping` → `B2: Y_ratio` → `B3: lpyr_tmp[0..2]` | `rg32Float` | `0x02AD4000` | `10.70 MiB` | `53.53 MiB` |
| `S6` | `B1: chr_pong` → `B3: g_slice` | `rg32Float` | `0x03588000` | `10.70 MiB` | `64.23 MiB` |
| `S7` | `B1: chr_var` | `rg32Float` | `0x0403C000` | `10.70 MiB` | `74.94 MiB` |
| `S8` | `B1: chr_accum` → fence → `B3: edr_out` | `rg32Float` | `0x04AF0000` | `10.70 MiB` | `85.64 MiB` |
| `S9` | `B2: rgb_out (1024²)` → fence → `B3: sdr_out` | `rgba32Float` | `0x055A4000` | `16.00 MiB` | **`101.64 MiB`** |
| — | Alignment slack inside fixed heap | — | `0x065A4000` | `6.36 MiB` | **`108.00 MiB`** |

*Pass A inside the same `108.00 MiB` heap:* `a_A = 40 px` → **`72.08 MiB`** (`73.84 MiB` w/ `a_A = 48 px`). Fallback `T=512` → `29.33 MiB` (`32.00 MiB` heap).

### 3.3 Pipelined Double-Buffering & Full `200 MP` RAM Ledger
- `2` command buffers max in flight (`AsyncSemaphore(value: 2)`), **every tile loop wrapped in `autoreleasepool {}`**.
- Timeline: Tile `k-1` flushes `Staging[1] → NVMe/DNG or HEVC` while Tile `k` runs GPU `Heap[0]` and Tile `k+1` loads `NVMe → Staging[1]`.
- **Sequential Export Rule:** Flush **DNG 1.4 OR HEIF `grid` one at a time** (never concurrent `267.8 MiB`!).
- **Exact `200 MP` Peak `phys_footprint` (`16384×12288`, 24 RAWs):** UIKit/Metal base `165.0` + AVF residual `55.0` + `.lrawstack` ROI window `96.0` + global `1/8` base/stats `80.0` + `Heap[0]` `108.0` + `Heap[1]` `108.0` + `2×32 MiB` staging `64.0` + sequential T11 muxer `180.0` + T8 GM (`4096×3072`) `52.0` + cmdbufs/PSOs `48.0` + Swift heap `24.0` + reserve `64.0` = **`1,044.0 MiB` (`1,094.7 MB`)** (`−405.3 MB` under `1,500 MB` cap!).

---

## 4. Sub-Pixel Parallax Physics & Experimental Tripod Micro-Nudge (Track 10)

- Angular-to-pixel shift: `Δp = f_px · tan(Δθ)` (`1×` `f_px = 2,980 px` → `0.25 px = 17.3″`, `1.0 px = 69.2″`; `0.5×` `f_px ≈ 1,455–1,514 px` → `~2×` larger angle needed!).
- **Handheld physiological tremor (`6–12 Hz`, `0.1–0.5° RMS`):** Generates ideal `[0, 2) × [0, 2)` Bayer unit-cell sub-pixel diversity naturally (`0.5×` relies 100% on tremor; `1×` Sensor-Shift OIS damps tremor while passing `~0.2–1.5 px` residual shifts!).
- **Optional Experimental Tripod Micro-Nudge (User Opt-In ONLY):**
  - Strictly gated on Track 3 tripod detection (`|ω|_RMS < 0.003 rad/s`) and short exposures (`t_exp ≤ 1/60 s`).
  - Fires **`CoreHaptics` `CHHapticEngine` `.hapticTransient`** pulse (~150–200 Hz 1D LRA!) strictly **between** frames followed by explicit settle delay `Δt_settle` (`80–200 ms`, **NEVER during exposure**!).
  - **1× OIS Caveat:** Sensor-Shift OIS control loop may cancel small micro-nudges; `0.5×` lacks OIS so couples cleanly.
  - **Diagnostics & Auto-Abort:** Log achieved `(dx, dy)` ICA shifts modulo `2` over the Bayer `[0, 2)²` cell (shift entropy metric `H_shift`), auto-abort if median shift `< 0.15 px` (OIS cancelled) or intra-frame blur detected! Never trigger when microphone/audio session conflicts.

---

## 5. Hardware `VideoToolbox` HEVC Main10 + Tiled HEIF (`grid`) Muxer (Track 11-B)

### 5.1 `VTCompressionSession` Configuration (`512 × 512` Tiles)
- Reuse **ONE** hardware session per tile size (`tileSize = 512`).
- Input `CVPixelBuffer`: **`kCVPixelFormatType_420YpCbCr10BiPlanarFullRange` (`'xf20'`)**, `kCVPixelBufferMetalCompatibilityKey: true`. **Outer edge tiles MUST be replicate-clamped** (NOT zero-padded — prevents black DCT/SAO border bleed!).
- Properties:
  - `RequireHardwareAcceleratedVideoEncoder = true`
  - `ProfileLevel = kVTProfileLevel_HEVC_Main10_AutoLevel`
  - `RealTime = false`, `AllowFrameReordering = false` (no B-frames!), `MaxKeyFrameInterval = 1` (all-I), `Quality = 0.88` (`0.85–0.92`)
  - `ColorPrimaries = P3_D65`, `TransferFunction = sRGB`, `YCbCrMatrix = ITU_R_709_2`
  - Submit each tile with `kVTEncodeFrameOptionKey_ForceKeyFrame = true`. Extract length-prefixed NALUs (4-byte BE, NOT Annex-B!) + **`hvcC`** atom — **verify byte-identity of `hvcC` across every tile**; emit a distinct `hvcC` property box if any byte differs!
- **Public API only:** Do **NOT** touch private `CMPhoto` / undocumented Xcode 27 4:4:4 symbols. Note `VT` lacks a public deblocking-disable key.

### 5.2 Exact Big-Endian ISO/IEC 23008-12 (`heic` / `mif1`) Box Layout

| Box | Kind | Exact Field Layout (All Big-Endian) | Size / Rule |
|---|---|---|---|
| `ftyp` | Box | `major='heic'`, `minor=0`, `compat=['mif1','heic','heix'(,'tmap')]` | `28 B` (`32 B` w/ `tmap`) |
| `hdlr` | FullBox v0 | `pre_defined=0`, `handler_type='pict'`, `reserved[3]=0`, `name=""\0` | `33 B` |
| `pitm` | FullBox v0 | `item_ID:u16 = grid_id` (SDR base!) | `14 B` |
| `infe` | FullBox v2 | `item_ID:u16`, `protIdx:u16=0`, `item_type` (`'grid'`/`'hvc1'`/`'Exif'`/`'tmap'`), `name=""\0` | `21 B` each (`flags=1` hides tiles/thmb/gmap!) |
| `iref` | FullBox v0 | Plain sub-boxes `[sz][type][from:u16][cnt:u16][to[cnt]:u16]`: `'dimg'`(`grid→tiles` row-major), `'cdsc'`(`Exif→grid`), `'thmb'`(`thmb→grid`), opt `'dimg'`(`tmap→[grid,gmap]`) or `'auxl'` | Strictly ordered |
| `grpl/altr` | FullBox | `[tmap_id, grid_id]` | **Preferred HDR FIRST** |
| `hvcC` | Box | Verbatim 23 B header + VPS/SPS/PPS arrays from `VT` atom (`lengthSizeMinusOne == 3` → 4 B BE NALU lengths) | Hash-compare every tile! |
| `ispe` | FullBox v0 | `image_width:u32`, `image_height:u32` (pre-rotation!) | `20 B` (**`essential = 1`**) |
| `colr` | Box | SDR grid `prof` with Display P3 ICC, `tmap` full-range `nclx (12,16,6,1)`, gain grid `nclx (2,2,2,1)` | `essential = 1` per item, 19 B for each `nclx` |
| `pixi` | FullBox v0 | `num_ch:u8=3`, `bits:u8[3]=[10,10,10]` (8-bit mono GM: `1`, `[8]`) | `16 B` / `14 B` (**`essential = 0`**) |
| `irot` / `imir` | Box | `irot`: CCW `0..3 × 90°`; `imir`: `axis=0` (top↔bottom), `axis=1` (left↔right) | `9 B` (**`essential = 1`**; prefer baked upright!) |
| `auxC` | FullBox v0 | `"urn:com:apple:photo:2020:aux:hdrgainmap\0"` (Apple legacy option) | `52 B` (**`essential = 1`**) |
| `ipma` | FullBox | `v=0` `u8 (ess<<7|idx)` (`v=0,flags=1` `u16` if `ipco > 127` props!) | `essential=1` on `hvcC,ispe,irot,imir,auxC` |
| `iloc` | FullBox v1 | `offSz=4` (`8` if `>4GiB`), `lenSz=4`, `construction_method=0`, abs byte offsets past `mdat` hdr | `1` extent per item |
| `grid` payload | Raw `mdat` | `v=0`, `flags=0` (`u16` dims ≤65535), `rows_minus_1:u8`, `cols_minus_1:u8`, `outW:u16BE`, `outH:u16BE` | `8 B` (`columns*512 ≥ outW`) |

- **200 MP Output Sizes & Muxer Peak:** `16384×12288` = `768` tiles (`0%` waste), **`19.2–48.0 MiB` HEIC**, muxer peak **`~115.4 MiB`** (`~136 MiB` w/ `+30 MiB` VT safety reserve; **`131.4 MiB`** DNG16 sequential!). Save via `PHAssetCreationRequest` with `shouldMoveFile = true`.
- Validate with `heif-info`, `exiftool`, `dng_validate`, Apple Photos and Lightroom. Inspect tile seams, orientation and shadow gain on iPhone15,5. Resolve each essential color association and both `dimg` inputs before parsing the 62 or 142 byte `tmap`.

---

## 6. Swift 6 Module Breakdown & Unit Tests

- `Sources/UltraHD/BayerMFSR.swift` — Quad `L0` proxy, ICA alignment, structure tensor, anisotropic gather (`K1–K11`), Wronski robustness (`s1=2.0`, `s2=12.0`, `t=0.12`).
- `Sources/UltraHD/TiledOOCEngine.swift` — `2 × 108.00 MiB` `.placement`/`.untracked` `MTLHeap` allocator, `MTLFence`/`MTLSharedEvent` phase aliasing, `.lrawtmp` `F_NOCACHE` I/O, `T=1024 → 512` fallback, `autoreleasepool` double-buffer loop.
- `Sources/UltraHD/TripodMicroNudge.swift` — Opt-in `CoreHaptics` `.hapticTransient` inter-frame pulse, settle timer, shift-entropy & blur auto-abort diagnostics.
- `Sources/Export/HEIFGridMuxer.swift` — Public `VTCompressionSession` Main10 tile encoder + zero-dependency ISOBMFF `ftyp`/`meta`/`grid`/`tmap`/`mdat` streaming muxer.
- `Tests/Phase4VectorTests.swift` — Asserts `TestVectors.json` `phase4` (structure tensor eigenvalues/eigenvectors/`ω⁻¹`, kernel weights, `100 MP` `11520×8640` & `200 MP` `16128×12096` tile/apron grids @ `T=1024` & `T=512`).
