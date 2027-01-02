# LumenRaw 2.0.2 (19) changes

Build 18 base `0f6adc6ec6c80fdcf9f9884cfcb5a721bb38450a`. The follow-up to `bbe336f791c70e0bc48d4c35b57073a7599df1ba` keeps build 19. Windows verification passed. Native Apple compilation and the iPhone 15 Plus exit gate remain open.

## Changes and evidence

- **B15-BLK-02** — A Metal function constant specializes unit-exposure 420f for Permanent Trails and Huber Smooth. Every observation must qualify. Comet, Tukey, scaled exposures and other formats keep the generic path. A variant must preserve SIMD width, threadgroup capacity and static memory bounds. IC-LK skips redundant clamps only inside the existing finite interior checks. Both 16×16 blend kernels retain their FP32 state and ordered updates. The host compared 221,184 generic and 27,648 specialized transfer vectors bitwise against Build 18 and checked batch sizes 1–6, tails, rejected warps, warmup and both estimators. These comparisons do not measure Apple8 speed or occupancy.
- **GPU diagnostics** — Each command records which timestamp encoders succeeded. A fallback to an ordinary encoder suppresses the incomplete report before reading stale slot data. All 12 combinations with and without a checkpoint passed the host mask model. The blender source with `LR_GPU_DIAGNOSTICS` disabled is unchanged from `bbe336f`. The opt-in path excludes `stress30`.
- **B15-HIGH-03** — Probe 2 constructs a plumb line's plane from gravity and the center ray at the same instant. It rotates the normal to each endpoint and intersects the endpoint's center row using its own intrinsics. Measured skew still feeds the readout fit. Rolling-shutter shear no longer enters the geometric normal. Edge tracking, row geometry, clock search and acceptance gates are unchanged.
- **B15-HIGH-01** — Only the Wide still demosaic constants carry the eligibility bit. The kernel also requires 4032×3024, zero accumulated frames, the expected CFA and the existing ISO 126–199 transition band. Same-phase gradients and a two-sided edge check protect resolved texture before green matching. The existing 26×26 halo suffices. Static threadgroup storage remains 8,736 bytes. The calibration layout, tone pass and exporter are unchanged.
- **Probe 6** — Raised the dark pair-mean floor from 0.25 to 2 DN on the 3567-DN range. Kept the 3×MAD term, exposure retry, finite checks, strict n > 3500 and unclipped difference variance. Synthetic quantization, hot pixels and 3500/3501 boundaries passed. The Build 18 summary lacks the rejected pixels needed to reconstruct a new retained count.

## ISO 160 texture and edge response

The 4032×3024 neutral chart uses the ISO 160 DNG calibration and live ISO 143.82812. Each run covers 64 combinations of four levels, four periods and four directions (horizontal, vertical and two oblique). Contrast is the input fundamental's amplitude relative to the frozen Build 18 shader. The clean chart retained 100% in green, linear P3, Natural display and the 16-bit master. The noisy chart uses identical synthetic samples for both shaders from the DNG green noise model.

| Minimum 16-bit master contrast across directions | 4 px | 6 px | 8 px | 12 px |
|---|---:|---:|---:|---:|
| Clean, all levels | 100% | 100% | 100% | 100% |
| Noise, 0.10 | 98.052727% | 98.307781% | 99.237464% | 99.748966% |
| Noise, 0.20 | 98.993169% | 99.239263% | 99.527229% | 99.842042% |
| Noise, 0.40 | 99.050288% | 99.177588% | 99.585070% | 99.841029% |
| Noise, 0.70 | 100% | 100% | 100% | 100% |

Maximum error across 216 slanted steps was 2.23732e−8. Five softened slanted edges retained at least 99.99697% of the Build 18 gradient norm. Host RGB output matched Build 18 bit for bit at ISO 32, 100, 125, 400, 640, 800, 2000, 2500 and 8000 and for all four Ultra-Wide CFA parities, including the odd/odd crop with red index 3.

## Calibrated DNG replay

All 25 non-overlapping 200×200 tiles in the 1000×1000 center passed the 0.11% absolute limit in each of three looks at both stages (150/150). The table gives signed center values and the largest absolute tile and display-bin values for ISO 160. These are host reconstructions from the exported DNG.

| Look | Display center | Master center | Worst display tile | Worst master tile | Worst display bin |
|---|---:|---:|---:|---:|---:|
| Natural | −0.00360803% | +0.00125996% | 0.09460486% | 0.04859838% | 0.09556837% |
| Soft | −0.00376248% | +0.00159854% | 0.09947924% | 0.05114031% | 0.09836452% |
| Chrome | −0.00471619% | +0.00069708% | 0.10046128% | 0.05202270% | 0.08136044% |

All 12 display-bin checks passed over [0.01, 0.05), [0.05, 0.10), [0.10, 0.20) and [0.20, 0.40). Natural's central 200 changed from +2.24268% in the Build 18 replay to −0.00887%. ISO 640 (live 620.3077) retained +0.0245001%/+0.0252443% whole-frame G/Y, +0.06127266% Natural display center and +0.01579167% master center.

## Probe 2 verification

The seven-second pitch and yaw simulation used per-row exposure times, 30 fps, 8.70 ms readout and both directions. All four sweeps recovered the exact −40 ms offset. The control projects raw skew as in `bbe336f`.

| Lens | Worst control px/frame | Worst corrected px/frame | Minimum row correlation | Fitted readout |
|---|---:|---:|---:|---:|
| Wide | 3.667645 | 0.01028846 | 0.99999940 | 9.33698–9.33726 ms |
| Ultra-Wide | 3.682632 | 0.04165914 | 0.99999311 | 9.34435–9.34456 ms |

The existing row regression uses velocity across adjacent frames. At 3.1 Hz it still overestimates the simulated readout by 0.64 ms. The fit and correlation were identical to the control. Pure yaw recovered −27/−40 ms and 7.906/8.695 ms with a worst residual of 0.041101 px/frame. Ambiguous clocks, gyro gaps and incorrect axes or units still fail.

Offline replay requires one sweep per lens and no USB errors. Empty, incomplete, duplicate and unknown-lens cases failed as expected. A synthetic two-lens JSON round trip checked all 402 costs. Each deferred `sweepF64LE` is capped at 256 edges, 1,024 gyro samples and 201 costs. Build 18 saved only aggregate fits, so its 118.66/88.76 px/frame failures require fresh device sweeps. Use `python -B Tests/build19_host.py <result.json>` with the new capture.

## Verification and remaining acceptance

- All seven suites from `build13_host.py` through `build19_host.py` passed with bytecode disabled. The Zig replay passed all ten Wide DNGs (six baselines, Build 17 ISO 125/640/2500 and Build 18 ISO 160). `build12_windows.py` passed syntax and configuration checks. PowerShell 5.1 and 7 passed both 206-step offline runs and parser checks. PSScriptAnalyzer reported zero findings on five scripts in each shell.
- Verify the extra still shader work, timestamp fallback, warmed GPU timing, occupancy and memory on Apple8. The Build 16 and 18 command totals alone cannot isolate the 31.94 ms Trails delta.
- Require native Swift 6 and Metal compilation, then two independent same-mailbox Probe 2 sweeps on both lenses, matched dark pairs, original HEIC detail and parity, suite and both cooled 60 s stress runs. Require 1800 accepted frames, 300 batches each below 180 ms including checkpoints, no drift, drops, spills or border defects, idle below 300 MB and peak below 1450 MiB. Recheck all Build 17–18 hardware wins before closing P0.
