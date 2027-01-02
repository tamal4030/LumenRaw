# LumenRaw 2.0.2 (19) changes

Base `0f6adc6ec6c80fdcf9f9884cfcb5a721bb38450a` on main. The Windows verification gate passed. Apple compilation and the iPhone 15 Plus exit gate remain open.

## Changes and evidence

- **B15-BLK-02** — A Metal function constant specializes unit-exposure 420f for Permanent Trails and Huber Smooth. Every observation must qualify. Comet, Tukey, scaled exposures and other formats keep the generic path. A variant must preserve SIMD width, threadgroup capacity and static memory bounds. IC-LK skips redundant clamps only inside the existing finite interior checks. Both 16×16 blend kernels retain their FP32 state and ordered updates. The host compared 221,184 generic and 27,648 specialized transfer vectors bitwise against Build 18 and checked batch sizes 1–6, tails, rejected warps, warmup and both estimators. These comparisons do not measure Apple8 speed or occupancy.
- **B15-HIGH-03** — Probe 2 now projects the tracked line from the middle frame to both endpoints with time-ordered gyro rotations and each endpoint's intrinsics. The previous local derivative used a single camera matrix for a finite optical displacement. Tracking, sensor axes, row geometry, clock search, ambiguity rejection and repeat-save gates are unchanged. The independent host model recovered −27/−40 ms and 7.906/8.695 ms on synthetic sweeps, with a worst 0.0411 px/frame residual. Build 18 saved only aggregate fits. Its 118.66/88.76 px/frame errors remain historical failures. Deferred fits now include a bounded `sweepF64LE` payload after capture, capped at 256 edges, 1,024 gyro samples and 201 clock costs. Pass a fresh Probe 2 result JSON to `python -B Tests/build19_host.py` to compare all costs.
- **B15-HIGH-01** — The 12 MP Wide still kernel matches axial and diagonal green support in the affected sensitivity range, using the existing calibrated read-noise floor. The adjustment fades in from ISO 126 to 140 and out from 175 to 199. It protects resolved steps and highlights. No extra pass, tile storage, global noise recalibration, tone curve or exporter change. The three-look calibrated replay uses the logged live readings 143.82812 and 620.3077. All ten Wide DNGs passed both historical and current gates. Maximum neutral slanted-step error was 2.24e−8 across 216 cases.
- **Probe 6** — Raised the dark pair-mean floor from 0.25 to 2 DN on the 3567-DN range. Kept the 3×MAD term, exposure retry, finite checks, strict n > 3500 and unclipped difference variance. Synthetic quantization, hot pixels and 3500/3501 boundaries passed. The Build 18 summary lacks the rejected pixels needed to reconstruct a new retained count.

## Calibrated replay

Signed checkerboard percentages use the audit's 1000-pixel center. These are host reconstructions from exported DNGs.

| ISO and look | Display center | 16-bit master center | Display central 200 |
|---|---:|---:|---:|
| 160 Natural | +0.00233% | +0.00332% | −0.00887% |
| 160 Soft | +0.00248% | +0.00377% | −0.01526% |
| 160 Chrome | +0.00197% | +0.00297% | −0.00072% |
| 640 Natural | +0.06127% | +0.01579% | — |

ISO 160 Natural was +0.45358% at center and +2.24268% in the central 200 in the Build 18 replay. Its saved HEIC measured +0.50796% and +2.62418%. Across all three Build 19 looks, the largest absolute center-bin result over [0.01, 0.05), [0.05, 0.10), [0.10, 0.20) and [0.20, 0.40) was 0.10209%. ISO 640 retained +0.02450%/+0.02524% whole-frame G/Y and +0.06192% in the historical 1024 display crop.

## Verification and remaining acceptance

- `build13_host.py` through `build19_host.py` passed with bytecode disabled. The ten-file Zig run included six baselines, Build 17 ISO 125/640/2500 and Build 18 ISO 160. Windows Swift syntax, configuration, Phase 2 and Build 12 checks passed. Both PowerShell 5.1 and 7 passed the offline matrix, parser and analyzer checks with zero analyzer findings.
- The opt-in Swift condition `LR_GPU_DIAGNOSTICS` enables per-slot GPU timestamp pairs for registration, blend and snapshot on supported traced video passes. It excludes `stress30` and compiles out of the acceptance build. Compare warmed timing, register pressure, startup and memory with both new pipeline variants. Build 16 and 18 command totals alone cannot isolate the 31.94 ms Trails delta.
- Require native Swift 6 and Metal compilation, then two independent same-mailbox Probe 2 sweeps on both lenses, matched dark pairs, original HEIC detail and parity, suite and both cooled 60 s stress runs. Require 1800 accepted frames, 300 batches each below 180 ms including checkpoints, no drift, drops, spills or border defects, idle below 300 MB and peak below 1450 MiB. Recheck all Build 17–18 hardware wins before closing P0.
