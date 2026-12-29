# Phase 2 Implementation Handbook — `PRO` + Spectre-Class `LONG EXP`

Distilled from Tracks 2, 3, 4, and 14. Read alongside `01_CORE_CONTRACTS.md`, `SharedABI/LumenRawABI.h`, and `Verification/TestVectors.json` (`phase2`).

---

## 1. App Mode Switcher & `PRO` Tone Calibration (`Natural` vs. `Flat`)

- **UI Architecture (Portrait & Pro Landscape):** 4-mode rail: `PRO` | `LONG EXP` | `HDR` | `ULTRA HD`.
- **`PRO` Mode (`Natural` vs. `Flat` Profiles):**
  - Input RAW decoded via runtime `(dngScaleFactor, rawShift, rawMask)` from `FrameTelemetryRecord` and normalized against **post-BL physical clip ceilings** (NOT `WhiteLevel = 4095`!):
    - `1× Wide`: `c_clip_norm = 0.83354`, `c_safe = 0.78353` (`0.94 × c_clip_norm`)
    - `0.5× UW`: `c_clip_norm = 0.87716`, `c_safe = 0.82453`
  - **`Natural` (default):** Mild S-curve / AgX-Natural (`power = 1.18`, `sat = 1.22`), shadow toe anchored to ISO read noise (`L_toe ≈ 2.5 * sigma_read_lin`), slight highlight shoulder starting at `0.78 × c_clip_norm`.
  - **`Flat` (grading base):** Gentle midtone/shadow lift (`gamma_lift ≈ 1.25–1.35` log-domain shoulder, `power = 1.00`, `sat = 1.05`, no crushed blacks), strictly preserving headroom up to `c_clip_norm` with neutral highlight desaturation above `c_safe`.
- **Triggers & Ergonomics (Mandatory Phase 2):**
  - Self-Timer (`Off`, `3s`, `10s`) with acoustic/visual countdown; never dim screen before countdown completes.
  - Hardware Volume Shutter (`AVSystemController` / `UIEvent` volume interception or iOS 17.2+ `AVCaptureEventInteraction` — prefer public **`AVCaptureEventInteraction`** on iOS 17.2+/27!).

---

## 2. Continuous-Duty-Cycle Capture & Anti-Beading Physics (Track 2)

### 2.1 Why Apps Like Spectre Bead
On rolling-shutter CMOS sensors, the inter-frame blind gap is:
$$t_{\text{gap}} = t_{\text{frame}} - t_{\text{exp}}, \qquad \eta = \frac{t_{\text{exp}}}{t_{\text{frame}}}$$
*Key insight:* `t_gap` is **NOT** equal to full sensor readout time `t_read` (~8–16 ms); each row resets immediately after its own readout completes, leaving only vertical-blanking / reset-guard overhead `ε` (`0.3–1.0 ms`).
- **Angular/pixel gap for moving point light** (velocity `v`, distance `d`, angular speed `ω = v_⊥ / d`, focal length `f_px`):
  $$\Delta p_{\text{gap}} = f_{\text{px}} \cdot \tan(\omega \cdot t_{\text{gap}})$$
  - `1×` (`f_px = 2,980 px`) vs `0.5×` (`f_px ≈ 1,455–1,514 px`, `p ≈ 1.00–1.06 µm`): **1× shows ~2× longer gaps** in pixels for the same angular speed.
  - Photo-output loops (`AVCapturePhotoOutput`) incur `100–300 ms` ISP teardown/re-arm dead time → catastrophic dashed lines at short shutter speeds. Locking `exposureDuration ≈ frameDuration − ε` on `AVCaptureVideoDataOutput` achieves **`η = 99.0–99.9%` continuous duty cycle** (zero visible beading!).

### 2.2 Stream Routing Matrix (iPhone 15 Plus Non-Pro)

| Mode | Capture Path | Format Priority (`[VERIFY ON DEVICE]`) | Why |
|---|---|---|---|
| **`Light Trails`** | `AVCaptureVideoDataOutput` | **`xf20`** (10-bit full) → **`x420`** (10-bit video HLG_BT2020) → **`420f`** (8-bit fallback) | `99.0–99.8%` continuous duty cycle defeats beading |
| **`Motion Smooth` (Virtual ND)** | `AVCaptureVideoDataOutput` | Same (`xf20` → `x420` → `420f`) | Smooth continuous motion blur without gaps |
| **`Low-Light Bulb`** | `AVCapturePhotoOutput` (`bgg4`/`rgg4` RAW) | **`1.0 s` RAW stacking** (`~1.30 s` cadence) | **`+2.28 EV` read-noise SNR** vs 30 fps video over 60 s; `0.1 px` star gap (`1×`), `~0.106 px` (`0.5×`)! *(Fallback: `2 fps / 499 ms` video if handheld)* |

*Note:* `x422` (10-bit 4:2:2) and Apple Log are **Pro-only** — unavailable on iPhone 15 Plus.

### 2.3 Exact `AVCaptureDevice` Locking Sequence
1. Select Format 54 (`4032×3024` or highest `videoSupportedFrameRateRanges` range supporting `targetFPS`); query `availableVideoCVPixelFormatTypes` (`xf20` preferred, else `x420`, else `420f`).
2. `try device.lockForConfiguration()`:
   - `automaticallyAdjustsVideoHDREnabled = false` (**CRITICAL:** otherwise silently overrides frame duration!)
   - `isVideoHDREnabled = false` (or explicit `HLG_BT2020` when supported and mapped cleanly via §4.1!)
   - `if device.isLowLightBoostEnabled { device.automaticallyEnablesLowLightBoostWhenAvailable = false }`
   - `device.isSmoothAutoFocusEnabled = false`
   - `device.activeVideoMinFrameDuration = frameDur`; `device.activeVideoMaxFrameDuration = frameDur` (`CMTime(value: 1, timescale: fps)` or exact μs rational!)
   - Clamp `t_exp = min(frameDur - ε, device.activeFormat.maxExposureDuration)`, `ε = 0.3 ms` @ 30 fps / `0.4 ms` @ 15–10 fps / `0.5 ms` @ 5 fps / `1.0 ms` @ 2–1 fps. Call `setExposureModeCustom(duration: t_exp, iso: clampedISO)`.
   - Lock WB (`setWhiteBalanceModeLocked(with: gains)`) and focus (`setFocusModeLocked(lensPosition:)` — skip on fixed-focus `0.5× UW`!).
   - On `AVCaptureConnection`: `preferredVideoStabilizationMode = .off` (disables digital crop/warping; note `1×` physical Sensor-Shift OIS remains active in hardware!).
3. On `AVCaptureVideoDataOutput`:
   - `alwaysDiscardsLateVideoFrames = false` (detect drops explicitly via `CMSampleBuffer` PTS delta and `kCMSampleBufferAttachmentKey_DroppedFrameReason`!).
   - **Atomic Backpressure Counter:** `Synchronization.Atomic<Int>` `inFlightCount` capped at `maxInFlight = 3`. Increment in `didOutput`; drop explicitly & log `OutOfBuffers` if full rather than starving the `IOSurface` pool; decrement inside `MTLCommandBuffer.addCompletedHandler`.
4. **OLED & Power Saving:** Save initial `windowScene.screen.brightness`, dim to `0.05` after `5 s` on `≥ 1 m` runs, restore in `sceneWillResignActiveNotification`, `willTerminateNotification`, and exposure end. Set `UIApplication.shared.isIdleTimerDisabled = true` during active capture only. Throttle preview HUD to `10 Hz` (`1 m`) / `5 Hz` (`≥ 5 m`) / OLED-black status card.

### 2.4 Exact 10-Duration Operating Schedule Table

**EV-Preserving FPS Step-Down Rule:** Only lengthen `t_exp` (lowering FPS) when metered `ISO_33ms` can step down without clipping highlights:
$$\text{ISO}_{\text{new}} = \text{ISO}_{33\text{ms}} \cdot \frac{33.0}{t_{\text{exp,new}}\,[\text{ms}]} \ge \text{ISO}_{\min}\quad (1\times: 35,\; 0.5\times: 18)$$
Otherwise hold `30 fps / 33.0 ms` (bright urban traffic) and rely on thermal guard.

| # | Duration | Video FPS | `t_frame` | `t_exp` | Duty `η` | Video `N` | Bulb RAW `1.0 s` | Chunk `K` (Swap Period) | Max Temp Disk | Thermal / Power Est. |
|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| 1 | **`3 s`** | `30` | `33.3 ms` | `33.0 ms` | `99.0%` | `90` | `2 fr` | In-RAM | `0 MiB` | `~3.5 W` / `.nominal` |
| 2 | **`5 s`** | `30` | `33.3 ms` | `33.0 ms` | `99.0%` | `150` | `3 fr` | In-RAM | `0 MiB` | `~3.5 W` / `.nominal` |
| 3 | **`9 s`** | `30` | `33.3 ms` | `33.0 ms` | `99.0%` | `270` | `6 fr` | `K=150` (`5 s`) | `186 MiB` (1) | `~3.6 W` / `.nominal` |
| 4 | **`15 s`** | `30` | `33.3 ms` | `33.0 ms` | `99.0%` | `450` | `11 fr` | `K=150` (`5 s`) | `558 MiB` (3) | `~3.8 W` / `.nominal→.fair` |
| 5 | **`30 s`** | `15`* | `66.7 ms` | `66.3 ms` | `99.4%` | `450` | `23 fr` | `K=150` (`10 s`) | `558 MiB` (3) | `~3.1 W` / `.nominal→.fair` |
| 6 | **`1 m`** | `15`* | `66.7 ms` | `66.3 ms` | `99.4%` | `900` | `46 fr` | `K=150` (`10 s`) | `1.09 GiB` (6) | `~3.0 W` / `.fair` |
| 7 | **`2 m`** | `10`* | `100.0 ms` | `99.6 ms` | `99.6%` | `1,200` | `92 fr` | `K=150` (`15 s`) | `1.45 GiB` (8) | `~2.7 W` / `.fair` |
| 8 | **`5 m`** | `5`* | `200.0 ms` | `199.5 ms` | `99.8%` | `1,500` | `230 fr` | `K=150` (`30 s`) | `1.82 GiB` (10) | `~2.3 W` / `.fair→.serious` |
| 9 | **`10 m`** | `2`* | `500.0 ms` | `499.0 ms` | `99.8%` | `1,200` | `461 fr` | `K=60` (`30 s`) | `1.45 GiB` (compact) | `~1.9 W` / `.fair→.serious` |
| 10 | **`BULB`** | `2`* (`1 fps` / RAW) | `500 ms` | `499 ms` | `99.8%` | Unbounded | `~46 fr/m` | `K=60` vid / `K=20` RAW | **`≤ 1.45 GiB` cap** | `~1.8–2.1 W` (auto-compact `>8` chunks) |

*\*Clamp `fps = max(targetFPS, range.minFrameRate)` if Format 54 restricts minimum FPS (`[VERIFY ON DEVICE]`). Stop Open Bulb cleanly on user tap, battery `< 8%`, or `SystemPressureState.Level.shutdown`.*

### 2.5 Zero-Gap Checkpointing & Interruption Recovery (`"LRAWCHK1"`)
- Double-buffer chunk accumulators: swap active GPU buffer to NVMe flush queue every `K` frames (`K=150` for `30–5 fps`, `K=60` for `2 fps` = `186.05 MiB` `rgba32Float` per `4032×3024` chunk) so capture never stalls.
- Write **`Application Support/LumenRaw/InFlight/seg_XXXX.lrawchk`** with `LrawCheckpointHeader` (`128 B`, magic `"LRAWCHK1"`, CRC32C over header bytes `16..127` and payload, `F_NOCACHE` `pwrite`, atomic `fsync` + `rename` manifest update).
- **Rolling Compaction:** When `chunkCount > 8` (and `.nominal`/`.fair`), fold oldest pair via `1024×1024` tiled Neumaier reduction (`354 MiB` peak RAM) keeping disk `≤ 1.45 GiB`.
- **Crash/Call/Thermal Flush:** On `wasInterruptedNotification`, `.critical`, or `.shutdown`, flush active partial buffer inside `UIApplication.shared.beginBackgroundTask` (~25–30 s window). Next launch scans `InFlight/` for incomplete manifests and offers finalize recovery.

---

## 3. Real-Time Handheld Registration, Gyro Homography & RS Warp (Track 3)

### 3.1 Coordinate Transforms & Clock Synchronization
- `CMDeviceMotion` max iPhone rate = `100 Hz` (`CMBatchedSensorManager` is watchOS-only; zero public `>100 Hz` iOS 27 gyro/OIS telemetry API confirmed!).
- Store samples in `SPSCRingBuffer<LrawGyroSample>` (`96 B` exact scalar C-ABI; `2,048` slots = `192 KiB` live, `4,096` slots = `384 KiB` staged).
- **Device→Camera rotation `R_cam←dev` (`det = +1` SO(3)):** Back camera looks along `-Z_dev`, sensor `+X` is right in landscape-right (`+Y_dev` = up in portrait → standard `R_cam←dev` maps landscape-right `(x,y,z)_dev → (x,-y,-z)_cam`; apply exact orientation permute for Portrait / PortraitUpsideDown / LandscapeLeft / LandscapeRight!).
- **Single-Application PTS Offset Rule (CRITICAL):** `FrameTelemetryRecord.ptsHostSec` is **RAW un-offset host PTS**. `Track 3` computes `t_row0 = ptsHostSec + ptsOffset` **once**, then:
  $$t_{\text{mid}}(y) = t_{\text{row0}} + 0.5\,T_{\text{exp}} + \left(y - \frac{H}{2}\right) t_{\text{row}}, \qquad t_{\text{row}} = \frac{T_{\text{ro}}}{H}$$
  Never pass `exposureStartHostSec` into code that adds `ptsOffset` again!

### 3.2 Rotational Homography, Radial Distortion & Per-Row RS Warp
- SLERP / RK4 integrate `LrawGyroSample` quaternion `q_t` across `[t_mid(0), t_mid(H)]` with bias subtraction (`bias` estimated when `|ω| < 0.003 rad/s`).
- Per-frame homography (reference `r` ← target `t`):
  $$H_{t\to r} = K_r\,R_{t\to r}\,K_t^{-1}$$
  Scale intrinsics `(f_x, f_y, c_x, c_y)` by pyramid ratio `s` (for `0.5× UW`, subtract `ActiveArea.left = 96 px` from `c_x`!). Handle Apple `AVCameraCalibrationData.lensDistortionLookupTable` radial model: `p_d = dc + (1 + m(|p_u - dc|)) · (p_u - dc)`.
- **Single-Pass Rolling-Shutter Table:** Precompute `rowH[3024]` (`3024 × 9 floats = 109 KB`) mapping each row `y` via `H(y) = K_r R(t_mid(y)→t_ref) K_t^{-1}` (`< 0.01 px` RS error).
- **1× Sensor-Shift OIS Caveat:** Physical OIS actuator displacement is NOT fully reported in `CMDeviceMotion`, leaving **`6–7 px` residual error** on handheld gyro-only warps → **visual IC-LK refinement is mandatory!**

### 3.3 Coarse-to-Fine Metal IC-LK Alignment (Live `4.3 ms` @ 15–30 FPS)
- **Pyramid:** `L0` (`4032×3024` or half-res `2016×1512` live `r16Float`), `L1` (`1008×756`), `L2` (`504×378`), `L3` (`252×189`), `L4` (`126×95`) — hardware linear filtering allowed strictly on `r16Float`! (`L0` `r32Float` uses `readBilinearR32F`!)
- **Algorithm (Live Mode):** Initialize `SL(3)` 8-DOF homography from gyro `H_gyro`; run Baker-Matthews Inverse Compositional Gauss-Newton (Levenberg-Marquardt damping `λ = 1e-3`, `3–4` iters/level coarse-to-fine, `simd_sum` reductions into `2,176 B` threadgroup accumulator, in-buffer LDLT solve).
- **Auto-Tripod Hysteresis:** Switch to `warp = Identity` (zero blur!) when `|ω|_RMS < 0.003 rad/s` (enter tripod) and resume alignment when `|ω|_RMS > 0.006 rad/s` (exit tripod).
- **Fallback / Border Guard:** If `det(H_hess) < 1e-6` (blank wall/sky) or RMSE fails to decrease, revert cleanly to `H_gyro` (or drop frame if `|residual| > 16 px`). Write `validMask = 0` outside warped bounds `[0, W-1]×[0, H-1]` so black borders never average into the stack!
- **Peak RAM:** `78.7 MB` Live fused (`103.1 MB` standalone).

---

## 4. Float32 Linear Blending Math & Dark-Frame Calibration (Track 4)

### 4.1 Input Linearization (`linearize_raw_bayer` / `linearize_video_yuv_to_p3`)
- **RAW Bayer (`r16Uint`):** `D = float((raw >> rawShift) & rawMask) * dngScaleFactor; L = (D - B_c) / (W - B_c)` (keep **signed** — never clamp `< 0` per frame!).
- **10-bit Video (`xf20` / `x420`):**
  - Unpack exact P010 MSB: `d10 = (u16 >> 6) & 0x03FFu`.
  - `xf20` full: `Y_n = d10 / 1023.0f`, `CbCr = (c10 - 512.0f) / 1023.0f`.
  - `x420` video: `Y_n = (d10 - 64.0f) / 876.0f`, `CbCr = (c10 - 512.0f) / 896.0f` (**do NOT clamp `941..1019` super-whites!**).
  - Convert YCbCr→RGB (`BT.2020` for HLG / `BT.709` for SDR), then apply exact **inverse EOTF**:
    - sRGB/P3: `x ≤ 0.04045 ? x/12.92 : pow((x+0.055)/1.055, 2.4)`
    - HLG inverse OETF (`a=0.17883277, b=0.28466892, c=0.55991073`): `E ≤ 0.5 ? (E²/3) : (exp((E-c)/a)+b)/12`, multiply scene-referred `hlgWhiteScale = 3.774f` (defer `γ = 1.2` OOTF to display!).
- **Luminance weights:** Display P3 `wY = (0.2289746, 0.6917385, 0.0792869)`; Rec.2020 `wY = (0.2627000, 0.6780000, 0.0593000)`.

### 4.2 Mode A — `Light Trails` (Constant Exposure + Gated Vector LSE)
- **Buffers:** `B` (`rgba32Float` static mean), `n_bg` + `M2_Y` (`rg32Float`), `T_sum` (`rgba32Float`, `.a = Z`), `T_meta` (`rg32Float`: `.r = m`, `.g = ΔY_peak`).
- **Warmup (`i < K_warm = 15`):** Unconditionally update `B` via Welford.
- **Steady-State Background Gate (`i ≥ 15`):**
  $$\sigma_{Y,B} = \sqrt{\max(M_{2,Y} / \max(n_{\text{bg}}-1, 1),\; \sigma_{\text{floor}}^2)},\qquad \sigma_{\text{floor}} = 0.004$$
  Admit to Welford update (`n_bg` capped at `1800`) iff `ΔY_i ≤ max(0.025, 3.5 σ_YB)` **AND** `|ΔY_i| ≤ 4.5 σ_YB`. Stationary streetlights enter `B` during warmup → zero fake trail bloom!
- **Pre-Saturation Chromaticity Recovery (Anti-White-Clipping):** When `max(RGB) ≥ c_guard` (`0.92` ISP / `0.830` `1×` / `0.870` `0.5×`) and `min(RGB) < c_guard`, borrow chromaticity from `r = 2..4 px` optical-bloom skirt weighted by `w_q = (M_q - m_q + 0.02) · Y_q` and blend via `smoothstep(0.85 c_guard, c_guard, M_i)`.
- **Streak Decay (Comet Mode — CRITICAL BUG FIX):** Every frame, when `γ_d < 1.0` (`γ_d = 2^(-1/(fps · τ_half))`) and `Z > 0`:
  $$Z \leftarrow Z\gamma_d,\quad \mathbf{T}_{\text{sum}} \leftarrow \mathbf{T}_{\text{sum}}\gamma_d,\quad \Delta Y_{\text{peak}} \leftarrow \Delta Y_{\text{peak}}\gamma_d,\quad \mathbf{m \leftarrow m + \ln(\gamma_d)}$$
  *(Without `m += ln(γ_d)`, new dimmer streaks get weight `exp(z_i - m) ≈ 0` and lock onto vanished old hues!)* Reset when `Z < 1e-6` or `ΔY_peak < 0.25 τ_trail`.
- **Gated LSE Update (ONLY when `ΔY_i > τ_trail = max(0.04, 5.0 σ_YB)`, `0.035` on `0.5×`):**
  Let `z_i = β · ΔY_i` (`β = 12.0`).
  - If `Z == 0`: `T_sum = I_i*`, `Z = 1`, `m = z_i`, `ΔY_peak = ΔY_i`.
  - Else if `z_i > m`: `a = exp(m - z_i); T_sum = T_sum*a + I_i*; Z = Z*a + 1; m = z_i`.
  - Else: `a = exp(z_i - m); T_sum += a*I_i*; Z += a`.
  - Resolved trail color `T_mean = T_sum / max(Z, 1e-6)` stays strictly inside the convex hull of observed streak hues!
- **Final Combine:** `α_trail = smoothstep(τ_trail, 2.5 τ_trail, ΔY_peak)`; `I_out = mix(B, T_mean * (Y_B + ΔY_peak) / max(dot(wY, T_mean), 1e-4), α_trail)` (cap HDR headroom at `hdrCap = 8.0` for Track 8!).

### 4.3 Mode B — `Motion Smooth` / Virtual ND (Constant Exposure + Huber/Tukey)
- Effective ND gain: `ΔND = log2(N_eff)` stops (e.g. `450` frames ≈ `8.8 stops` SNR/blur equivalent; Kish `N_eff = (Σw_i)² / Σw_i²`).
- **Warmup (`i < 12`):** Unweighted Welford mean `μ` + variance `M2`.
- **Steady-State Outlier Rejection:** Compute `u_i = (Y_i - Y_μ) / (s_motion · σ_Y)`, where `s_motion = 1.0` (`crowdErase`) or `2.0` (`waterSmooth` so real foam stays smooth!).
  - **Huber (`k = 1.345` default; `2.0` water):** `w_i = |u_i| ≤ k ? 1 : k / |u_i|`.
  - **Tukey biweight (`c = 4.685`):** `w_i = |u_i| < c ? (1 - (u_i/c)²)² : 0`.
  - **Scene-change safeguard:** Reset pixel run if rejected consecutively `> 60` frames (`rejectRunLimit = 60`).
  - **Optional `P²` quantile anchor** (`LRP2State`, `32 B` stride, half-res = **`93.02 MiB`** @ 12 MP) seeds `μ` cleanly in crowded scenes without storing `N` frames!

### 4.4 Mode C — `Low-Light Bulb` (True Light Amplification + Dark Calibration)
- **Signed Neumaier Double-Single Sum (`2 × r32Float`: `S_hi`, `S_lo`):**
  Accumulate **signed** `x_i = L_i - D_match` with soft negative guard `floor = -6.0 · σ_read_lin` — **NEVER clamp `x_i < 0` per frame** (rectifying negative read noise creates `+11.8σ` positive shadow bias over long stacks!).
- **Stops gained:** `ΔEV = log2(N)` (`SNR ∝ √N` in shot/read-limited regimes). Resolve final: `L_out = max((S_hi + S_lo) / N_scale, 0.0f)`. Keep `N_scale = 1` for linear DNG amplification or export `hdrScale` for Track 8!
- **Master Dark-Frame Library:** Keyed by `(lens, iso, shutter, thermalStateBucket, format)`. Build from `M = 5–9` dark frames using robust median / sigma-clipped mean.
  - **Arrhenius thermal scaling:** `D(T, t) ≈ B_0 + I_d(T_0) · t · 2^((T - T_0)/ΔT)` (`ΔT ≈ 6–8 °C`). Since no public iOS API reports raw sensor die temperature, solve empirical scalar `κ_dark ∈ [0.25, 16.0]` from dark/masked residuals or user-matched thermal bucket!
  - **Hybrid Smooth + Sparse Dark Subtraction:** Split master dark into `64×48` smooth amp-glow surface (`12 KB` `r32Float`!) + sparse hot-pixel list (`LRSparseDarkEntry`, `8 B` `(linearIdx, darkRate)`) flagged where `|x - med_3x3_sameCFA| > k · MAD`. Avoids adding `√M` read noise floor across clean pixels!
  - **Transient cosmic-ray / satellite rejection:** `kTempReject = 5.5` (`0` = disabled for meteor showers!).
  - **Overscan OB note (`4224×3024` `0.5× UW`):** Do **NOT** assume columns `0..95` / `4128..4223` are optically shielded black pixels until Day-1 dark-frame probe confirms shielding!

### 4.5 Export Targets
- **10-bit Display P3 HEIC** (via Track 7 + Track 8 Gain Map: 3-ch RGB for `Light Trails` & `Low-Light Bulb`!)
- **16-bit TIFF** (linear or P3 via `ImageIO`) / **JPEG**
- **Optional 16-bit Linear DNG 1.4** (`Low-Light Bulb` RAW stack via Track 11)

---

## 5. Exact Metal Kernel Signatures (`LumenRawABI.h`, Zero `.sample()` on `fp32`)

```metal
kernel void linearize_raw_bayer(
    texture2d<uint,  access::read>  rawIn    [[texture(0)]],
    texture2d<float, access::write> linOut   [[texture(1)]], // r32Float
    constant LRLinearizeParams&     p        [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]);

kernel void linearize_video_yuv_to_p3(
    texture2d<uint,  access::read>  yPlane   [[texture(0)]], // r16Uint (xf20/x420) or r8Unorm*255
    texture2d<uint,  access::read>  cbcr     [[texture(1)]], // rg16Uint
    texture2d<float, access::write> p3Out    [[texture(2)]], // rgba32Float
    constant LRLinearizeParams&     p        [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]);

kernel void longexp_light_trails_step(
    texture2d<float, access::read>       frameIn  [[texture(0)]], // rgba32Float
    texture2d<float, access::read_write> bgMean   [[texture(1)]], // rgba32Float
    texture2d<float, access::read_write> bgStats  [[texture(2)]], // rg32Float (n_bg, M2_Y)
    texture2d<float, access::read_write> trailSum [[texture(3)]], // rgba32Float (rgb=T_sum, a=Z)
    texture2d<float, access::read_write> trailMeta[[texture(4)]], // rg32Float (r=m, g=dY_peak)
    constant LRLightTrailParams&         p        [[buffer(0)]],
    constant float*                      rowH     [[buffer(1)]], // optional 3024*9 RS table
    uint2 gid [[thread_position_in_grid]]);

kernel void longexp_motion_smooth_step(
    texture2d<float, access::read>       frameIn  [[texture(0)]],
    texture2d<float, access::read_write> meanTex  [[texture(1)]], // rgba32Float
    texture2d<float, access::read_write> varMeta  [[texture(2)]], // rgba32Float (sumW, M2, rejRun, sumW2)
    device   LRP2State*                  p2Half   [[buffer(0)]],  // optional (93.02 MiB)
    constant LRMotionSmoothParams&       p        [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]);

kernel void longexp_bulb_accumulate_ds(
    texture2d<float, access::read>       rawLin   [[texture(0)]], // r32Float
    texture2d<float, access::read>       darkSm   [[texture(1)]], // r32Float 64x48
    device const LRSparseDarkEntry*      dSparse  [[buffer(0)]],
    texture2d<float, access::read_write> sumHi    [[texture(2)]], // r32Float (MTL_FAST_MATH=NO!)
    texture2d<float, access::read_write> sumLo    [[texture(3)]], // r32Float
    texture2d<float, access::read_write> wValid   [[texture(4)]], // r32Float
    constant LRBulbParams&               p        [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]);
```

---

## 6. Day-1 Device Calibration Probes (Wire Into Diagnostics View!)

Build a lightweight **Diagnostics / Probe Panel** inside Phase 2 so real `iPhone15,5` (`iOS 27.3`) data locks Phases 3 & 4 empirically on day one:

1. **14-bit Packing Probe:** Capture covered-lens frame → dump `CVPixelBuffer` FourCC, `observedMaxADU`, median DN, `BlackLevel` tag `0xC61A` (scalar vs 4-element) & `BlackLevelRepeatDim` `0xC619` → locks `(dngScaleFactor, rawShift, rawMask)`.
2. **Format 54 Video Capability Dump:** Log `availableVideoCVPixelFormatTypes` (`xf20` vs `x420` vs `420f`), `videoSupportedFrameRateRanges` min/max FPS, max locked `exposureDuration`, and real `mW` drain over 2 min @ 30 fps & 15 fps.
3. **Readout Time `T_ro` & PTS Sync Probe:** Sweep LED/screen strobe or rapid pan → measure exact `T_ro`, `t_offset` between `ptsHostSec` and `CMDeviceMotion.timestamp`, and Sensor-Shift OIS residual vs gyro-only warp.
4. **0.5× Overscan Shielding Test:** Capture dark frame on `0.5× UW` (`4224×3024`) → compare mean/std of columns `0..95` & `4128..4223` vs active `96..4127` to prove whether overscan is optically shielded OB or illuminated.
5. **ISO `35` / `18` Gain & PTC Probe:** Capture flat-field ramp across ISO `18/35/50/64/100/200/400/800/1600/3200/7840` → detect analog vs extended-low knee and fit `(S_c, O_c)` for DNG `NoiseProfile (51041)`.
6. **`OpcodeList1/2/3` Raw Dump:** Serialize full raw bytes + `(id, version, flags, paramSize)` and `GainMap` `MapOrigin`/`MapSpacing` from both lenses (`1×` and `0.5×`).
7. **Screen Brightness Restore Test:** Confirm `windowScene.screen.brightness` restores cleanly on resign/terminate/interruption.

---

## 7. Concrete Swift 6 Module Breakdown

- `Sources/LongExp/LongExpTypes.swift` — Duration presets (`3s`..`BULB`), `LongExpStyle` (`.lightTrails`, `.motionSmooth`, `.lowLightBulb`), `ProToneProfile` (`.natural`, `.flat`), `LRAWCHK1` codec & CRC32C.
- `Sources/LongExp/ContinuousCaptureEngine.swift` — `actor` on custom `DispatchSerialQueue`, Format 54 `xf20`/`x420`/`420f` + `1.0 s` RAW Bulb coordinator, `Atomic<Int>` backpressure, `AVCaptureEventInteraction`, OLED dimming, `beginBackgroundTask` flush.
- `Sources/LongExp/GyroAligner.swift` — `SPSCRingBuffer<LrawGyroSample>` (96 B), `R_cam←dev`, SLERP/RK4 `rowH[3024]`, auto-tripod hysteresis, Metal `SL(3)` IC-LK pyramid dispatch.
- `Sources/LongExp/LongExpBlender.swift` — Metal compute pipelines (compiled with `MTL_FAST_MATH = NO` for Mode C!), Welford / Huber / Tukey / Neumaier double-single, chunk swapper & rolling compaction (`≤ 1.45 GiB`), dark-frame library manager.
- `Sources/LongExp/LongExpShaders.metal` — `#include "LumenRawABI.h"`, kernels above + display preview (`rgba16Float`, EDR-aware).
- `Sources/Diagnostics/DeviceProbeRunner.swift` — Runs all 7 Day-1 probes above, exports JSON report.
- `Tests/Phase2VectorTests.swift` — Asserts `TestVectors.json` `phase2` (`xf20`/`x420` `>> 6`, `H_t_to_r`, comet LSE `m += ln(γ_d)`, Huber weights, Neumaier vs naive `fp32`).
