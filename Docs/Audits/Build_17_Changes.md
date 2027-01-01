# LumenRaw 2.0.2 (17) · P0 verification candidate

**Windows verification passed. P0 remains open.** Codemagic must compile the Apple targets. The installed candidate must then show moving live pixels, deliver the full A16 stress workload and pass the physical checks below. No Build 17 camera, timing, fit, write-volume or memory result was observed during this delivery.

## Baseline and evidence

The starting point was `main` at `0a29ace274a531118245cae86085230e7b11810b`, 2.0.2 (16). The target is Tamal's iPhone 15 Plus, `iPhone15,5`, A16 / Apple8, 6 GB, iOS 27.3.1 (24C101). The baseline records are local and excluded from this commit.

- `Docs/Audits/Build_16_Hardware_Verification.md` consolidates the physical passes and failures.
- Under `anti-gravity/build16/20270101T081100Z/`, `analysis/b16_blk00_diff_analysis.md` identifies the silent rendering paths. `analysis/telemetry_summary.md` and `logs/phase_a_summary.md` give the USB segments, temperatures, lock errors, interruptions and calibration results.
- `analysis/heif_summary.md` and `analysis/pixels_summary.md` separate container, pixel and parity evidence. `analysis/audit_crosscheck.json`, `analysis/audit_media_pixels.json`, `analysis/audit_crosscheck.py` and archived originals support the numerical comparisons.

Line numbers below refer to the candidate. The build identifier matches across `App/Info.plist:19–22`, `project.yml:34–36`, `codemagic.yaml:69–71` and `Tests/build12_windows.py:86–88`. The marketing version remains 2.0.2.

## 1. B16-BLK-00 and B15-HIGH-02 · live view

In 176/176 polls, delivered frames rose to 50,104 while completed renders and drawable allocation failures both stayed at zero. Both Luma observations were empty. Build 16 created a zero-frame paused MTKView with automatic resizing off. A detached or zero-size layer, an exact dimension comparison or a failed command could all exit without attribution. The evidence cannot determine which branch fired on that phone.

- `UI/MetalFinder.swift:11–154` restores automatic resizing, checks active scene, finite positive scale and pixel dimensions, synchronizes the view and layer before attaching, and retries delayed layout. Scene and app activation, orientation changes including an unchanged-size flip and teardown have explicit paths.
- `Metal/Preview.swift:15–133,165–189,253–355` tracks a generation across attachment and camera changes. A usable acquired texture sets the viewport. A dimension mismatch is counted and drawn. Nil acquisition retains backoff. The optional loupe has a separate retry deadline. Command failures log status and error. Late callbacks cannot satisfy new live or histogram gates.
- `Diagnostics/USBRemote.swift:113–125,402–418,519–531` reports `detached`, `rotation`, `drawableSize`, `backoff`, `nextDrawableNil`, `textureMismatch` and `cmdError` plus format, slot, encoder and other failures. `Processing/LongExpBlender.swift:656–708` and `Diagnostics/USBRemote.swift:249–251,306–310` distinguish developing completions from live ones. Calibration also has its own counter.
- `Diagnostics/USBTestRunner.swift:24–28,149–166,212–232,272–294,399–412` fails the suite before long probes on a stalled launch or missing lit Luma. A counter delta and zero drawable failures are required at handoffs and idle checks. `Tests/build17_host.py:117–154` checks the source and models stale, disabled, invalid, failed and wrong-path samples. On-screen visibility still requires a person.

## 2. B16-HARN-01 and B16-HARN-02 · serial USB verification

Changing lenses previously changed the SwiftUI task ID and canceled the mailbox. `UI/CameraView.swift:21,77–85` and `UI/CameraModel.swift:63–66,113–163` keep the remote session key independent of lens until completion. Transient inactivity retains the session. Background shutdown and interruption handling remain. `Diagnostics/USBRemote.swift:127–143,481–495,548–580` serializes requests, verifies the final acknowledgment before cleanup and preserves unacknowledged files on interrupted delivery.

Windows PowerShell 5.1 emits an entire JSON array as one pipeline object. `Tools/usb_matrix.ps1:2–55,68–110` captures the decoded value before array normalization for scenarios and manifests. It validates build 17, session, sequence, names, lengths and SHA-256. `Tools/usb_test.ps1:11–16` defaults to `Tools/Build17.json`. The explicit scenario switch and archived Build 16 scenario remain available.

The 206-entry scenario includes the three preview checks in lines 2–52, daylight and dim Wide originals in 53–55 and 128–131, both lens transitions before the deliberate recovery restart, and no Photos import. `Diagnostics/USBRemote.swift:170–175` extracts EXIF sensitivity. `Tools/usb_matrix.ps1:145–210` records `visual.jsonl`, checks recorded ISO, verifies stress traces and enforces the expected 120- and 150-frame prefixes. A blank or negative visual answer fails.

`Tests/MatrixChecks.ps1:25–75` exercises individual and multiple entries, malformed and nested data, stale, incomplete and duplicate results, traversal and corrupted digests. `Tests/CollectorChecks.ps1:26–56` covers stale launches, disconnected console, pass/fail and disagreement. `Tests/Build17Checks.ps1:1–160` simulates one mailbox across Wide → Ultra-Wide → Wide, then exercises the default collector in a temporary directory with simulated prompts and mobile transport through final ACK. Only the intentional kill causes a relaunch. This fixture never contacts a phone.

## 3. B16-NEW-01 and B15-BLK-01 · shutter grid

The six `seg3b` requests at ISO 35 were 114.837, 117.229, 114.161, 114.161, 114.837 and 114.161 ms. The old 100 ms ceiling bypassed reciprocal snapping, so the measured 111.105 ms missed the 0.500 ms tolerance. `Camera/LongExpTypes.swift:225–253` removes that ceiling. The 15 ms floor, guarded full duty, gain compensation, pinned ISO and drift limits remain. All six now target 1/9 s, about 0.0061 ms from the measurement. At 2 fps the 499 ms guarded duration still accepts a measured 500 ms period.

`Diagnostics/USBCommand.swift:13–15,27–29` and `Diagnostics/USBRemote.swift:213–223,313–316` validate an explicit expected cadence for the six dim captures in `Tools/Build17.json:145–157`. This expectation does not change capture scheduling. `Tests/build17_host.py:95–116` covers 1/2 through 1/33, the tie and both neighbors, and all 3,069 microsecond values in the observed interval. `Tests/Phase2VectorTests.swift:309–335` includes native production lock and checkpoint-header cases for CI.

## 4. B15-HIGH-01 · signed Wide parity

Build 16 daylight failures reproduced from the original mosaics. In an isolation run removing fringe desaturation, the ISO 32 green error fell to +0.01244% while the ISO 125 luminance error remained −0.14087%. A blanket green average also damaged the slanted-edge control. `Metal/Demosaic.metal:138–162,196–213,256–269` uses local evidence on both axes for ambiguous green interpolation. Supported near-clipped rays can contribute tapered evidence over one CFA pitch on low-ISO Wide. The high-ISO branch and Ultra-Wide suppression remain protected. No per-file correction, global parity offset, neural processing, sharpening or tone change was introduced.

`Tests/build17_raw.py:13–85` decodes the archived originals, checks sensor tags, restores Bayer codes and calls the strict Clang translation of the production shader. The reference labeled B11 is `TestResults/20270101-022418-062/images/wide_raw.dng`. Both errors use `100 × (mean even / mean odd − 1)` with `x + y` parity and double precision sums before tone mapping. Luminance uses P3 weights 0.2289746, 0.6917385, 0.0792869. The acceptance path is m2 at low ISO and m4 at ISO 2000/8000. Each absolute error must be ≤ 0.11% before rounding. Values below are signed percentages in green / luminance order.

| Original | ISO | Clipped sites | Build 16 replay | Build 17 replay | Alternate Build 17 mode |
| --- | ---: | ---: | ---: | ---: | ---: |
| IMG_5500 | 100 | 0 | −0.035503 / −0.032258 | −0.007982 / −0.006400 | m4 +0.035966 / +0.038146 |
| B11_wide_raw | 125 | 59,495 | −0.064289 / −0.097011 | −0.083384 / −0.079924 | m4 −0.028487 / −0.027461 |
| IMG_5501 | 2000 | 0 | −0.006748 / −0.005526 | −0.006748 / −0.005526 | m2 −0.009807 / −0.008255 |
| IMG_5502 | 8000 | 0 | −0.000037 / −0.000037 | −0.000037 / −0.000037 | m2 −0.000024 / −0.000025 |
| Build 16 suite/wide_raw | 32 | 3,371,967 | +0.182152 / +0.017057 | +0.091579 / +0.101158 | m4 +0.094437 / +0.102359 |
| Build 16 seg1/3-0 | 125 | 850,706 | −0.076129 / −0.140871 | −0.028580 / −0.061975 | m4 +0.001972 / −0.032362 |

All six pass both limits. B11 green magnitude increased within tolerance. The smallest margin is about 0.00884 percentage points on suite daylight luminance. The independent Build 16 report rounded the suite baseline to +0.18200 / +0.01694. The table uses the same host replay for both builds. Verify fresh daylight and dim originals again after sideloading.

## 5. B15-HIGH-03 and Probe 6 · measurement quality

**Rolling shutter.** Build 16 saved 0/8 fits. Wide saw up to 211 edges and only two usable pairs. Ultra-Wide saw at most three edges. A global strongest-edge search could switch bezels between frames, the Wide threshold was aggressive for softer edges and the operator could not see the target. Their individual contributions remain unmeasured.

- `Camera/CameraEngine.swift:177–180,1181–1244` binds the renderer to the correct surface. `Camera/ContinuousCapture.swift:420–489` drains synchronized gyro and measures the edge before offering a single retained image to an independent display queue. Display congestion drops display work without waiting on the measurement queue. `Metal/Preview.swift:253–291` and `Metal/Viewfinder.metal:23–40` support full-range 420f and high-bit full/limited 10-bit display. The measurement planes are unchanged.
- `Diagnostics/DeviceProbeRunner.swift:120–182,321–323,387–398,445–452` uses the existing USB viewport or a temporary manual preview with Stop. `UI/MetalFinder.swift:159–173` mounts it only for a running manual sweep. The standard camera layout and controls remain unchanged.
- `App/LumenRaw-Bridging-Header.h:3` exposes `Diagnostics/ReadoutEdge.h:1–59`. `Diagnostics/ReadoutTrace.swift:12–176` tracks polarity, predicts the next center and separates reacquired tracks. Wide retains 80, Ultra-Wide uses 45 to acquire and 35 to track with four consistent votes in five rows. At 30 fps the search radius reaches 216 pixels. Top, center, bottom and time-weighted linearity must agree. Inspect `dtFail`, `velLow`, `velHigh`, `skewFail`, `gyroFail`, `linearFail`, `trackFail`, `dirCounts`, row/center failures and gyro gaps.
- `Diagnostics/USBRemote.swift:430–457` stages a measured pair before saving the second pair on agreement within 2 ms per lens. A failed pair cannot replace a good calibration. The automated suite measures without persisting. A manual run retains its valid-fit save path. Require bidirectional motion, at least 20 pairs, at least six per direction, correlation above 0.8, readout in 1–32 ms, gyro consistency, continuous preview and zero measurement drops.
- `Tests/Build17.c` ran the actual tracker on 400 soft-edge frames including both polarities, reversals, competing bezels and 8/10-bit inputs. Blank and isolated-row controls failed detection as expected. `Tests/build17_host.py:155–183` models tilted bidirectional motion at up to 5,600 px/s, 14 ms skew slope and 7 ms clock offset. The acquired physical gyro trace and the new Ultra-Wide threshold still need validation.

**Probe 6.** The first reported failure is consistent with a covered Wide pair at requested ISO 35 and 15 µs. Build 16 did not expose the failing phase or sub-clause. `Diagnostics/DeviceProbeRunner.swift:180–246` retains completed rows and logs lens, ISO, pair, phase, requested duration, both measured exposures, black levels, scale, mean, variance, original and retained sample counts, failed clauses and limits. `Diagnostics/PhotonTransfer.swift:53–62` requires finite positive variance, finite absolute mean below 0.015 and more than 3,500 sites. Threshold, leakage and nonfinite controls passed on the host. No paired evidence justified loosening these limits. Rerun the covered sweep and DC flat in one session.

## 6. B15-MED-03 · durable recovery

Two nonfatal `EXC_IO_WRITE` notices at about 1.074 GB and 4.299 GB coincided with repeated 195,084,288-byte snapshots. Their attribution to checkpoint writes is plausible. The aggregate notices do not identify each write.

- `Processing/CheckpointCRC.h:5–9` and `Processing/CheckpointCRC.c:29–122` operate on exact 32-bit words in chunks of up to 16,384 pixels. Alpha is omitted only when every word is exactly 1.0. Groups of 32 share identical high bytes per channel. Incompressible chunks fall back to plain RGB or RGBA. One 264,197-byte scratch buffer bounds the additional working set.
- `Camera/LongExpTypes.swift:368–399` and `Processing/CheckpointStore.swift:100–133,166–260` retain v1 and validate v2 codec, stored length, dimensions, 128-byte header, per-chunk bounds and exact file length. The payload CRC32C covers the restored bytes. The pending file is synced and renamed before the directory and manifest commits. Recovery tries the previous slot if the newest fails verification.
- `Processing/LongExpBlender.swift:820–899,1043–1092` retains the first 150-frame checkpoint, spacing of at least 30 s, terminal suppression and emergency prefix recovery. `Camera/ContinuousCapture.swift:163–180,400–406` reports spill bytes separately from committed snapshot frames, file bytes and write durations. The disk task releases the snapshot permit after the write.

`Tests/Build17.c:1–127` ran the production packer, unpacker and CRC with assertions enabled. The final Windows run measured the following synthetic payloads, excluding the 128-byte header. Encode times are host observations with concurrent tests, excluding disk I/O.

| Fixture | Raw bytes | Stored bytes | Reduction | Encode | Restored CRC32C |
| --- | ---: | ---: | ---: | ---: | --- |
| 4032 × 3024 linear gradient plus noise | 195,084,288 | 113,290,325 | 41.93% | 101 ms | `aed48e9e` |
| 4032 × 3024 random RGB words, alpha 1 | 195,084,288 | 146,316,941 | 25.00% | 179 ms | `c786598e` |
| Arbitrary RGBA, 16,385 pixels | 262,160 | 262,170 | 10 bytes overhead | 1 ms | `65ed3853` |
| 33 pixels with signed zero | 528 | 45 | 91.48% | <1 ms | `1e474f0d` |

Byte comparisons passed. The slot model rejected corrupt headers, changed payloads and short/oversized lengths, restored a 150-frame v2 prefix and fell back to a 120-frame v1 prefix. Native Swift header tests are in `Tests/Phase2VectorTests.swift:303–352`. The model does not run iOS filesystem synchronization, app termination or MetricKit.

## 7. B15-BLK-02 and B15-BLK-03 · full-resolution video

Build 16 `seg5b` started nominal at 32.00 °C. Trails averaged 190.41 ms with p95 192.63 ms and 151/151 batches over budget, delivering 909/1,800. Smooth rose from roughly 154–159 ms to over 180 ms before the reported thermal transition and delivered 973/1,800. Each spilled 42 frames. The roughly 46 ms difference from short tripod Smooth includes registration, warp sampling and scheduling differences. The recorded GPU interval covers the command buffer including snapshots. It cannot isolate the Trails kernel alone.

**Changes and costs.** `Metal/LongExpShaders.metal:78–109,151–201,286–361` reuses the normalized output site across observations. A full SIMD32 group shares integer R8 and RG8 reads through register shuffles. The aligned Y window is 10 × 6 and UV is 6 × 5. Group-wide validity and footprint checks keep border, oversized and non-420f cases on the scalar path. Dropped warps contribute zero. The clamped bilinear order, independent homography, row transform, transfer, optical skirt and FP32 accumulator sequence stay intact. Smooth delays scale and weight work until warmup has ended. Unit exposure bypasses three RGB multiplies per observation.

| Six full 4032 × 3024 observations, coherent 420f centers | Aligned | Tripod |
| --- | ---: | ---: |
| Integer texture reads per site per frame | 8 → 3 | 5 → 2 |
| Logical reads per batch | 585,252,864 → 219,469,824 | 365,783,040 → 146,313,216 |
| Logical requested bytes per batch | 877,879,296 → 292,626,432 | 658,409,472 → 219,469,824 |
| Added float2 shuffles per site per frame | 8 | 4 |
| Unit-scale scalar multiplies skipped per batch | 219,469,824 | 219,469,824 |

For six aligned centers, moving `((g + 0.5) / dim) × 2 − 1` outside the loop removes five repeats, or ten scalar operations of each kind per site, including ten divisions. The nine row coefficients per aligned observation remain. One admitted partially clipped hit can add four scalar skirt gathers, up to 32 aligned or 20 tripod reads. A fallback group retains the original read count and may recompute the warp. Physical input size is still 18,289,152 bytes per 420f frame. State read plus write per steady-state site is 64 bytes for Smooth and 48 for Trails background, with up to another 48 for active trail state. Cache misses, lane operations, contention and actual A16 bandwidth remain unmeasured.

`Metal/PipelineCache.swift:36–41` and `Processing/LongExpBlender.swift:444–510,584–635,776–899` require SIMD32 and dispatch 8 × 8 for video batches, 16 × 16 for other images and 256 × 1 for the solver. Registration, gyro coverage, the backlog and thermal protection stay enabled. `Camera/LongExpTypes.swift:38–92` keeps a single long-run slot and two short-run slots. No extra full-sized buffers were introduced. Production 60 s stays at 10 fps. USB alone requests `stress30`. Permanent Trails keeps zero warmup and its reverse-transition and absolute peak rules.

`Tests/build17_host.py:16–93` uses `Tests/build12_clang.py:60–71,109–116,215–218` to compare the exact baseline and candidate accumulation bodies on linear inputs. All 12 FP32 state vectors matched bitwise across 1–6 observation batches, partial tails, rejected warps, decay, Water and Crowds settings. The existing moving-light, first-frame, stationary-lamp and return checks passed. `Tests/Build17Gather.cpp:1–78` separately verified 320,000 scalar versus shared gathers and 12,192,768 normalized coordinates. Zig 0.14.1 Clang used `-O2 -UNDEBUG -ffp-contract=off -fno-fast-math -Wall -Wextra -Werror`. Static optimized LLVM IR for each Smooth state wrapper counted 10 fadd, 5 fsub, 13 fmul, 6 fdiv, 11 fcmp and 5 shufflevector instructions in both versions. That wrapper stubs the pixel source. The table counts the separate gather path. These measurements cannot establish net GPU instructions or a millisecond saving.

`Camera/ContinuousCapture.swift:180–201` records unrounded full batches. `Diagnostics/USBRemote.swift:306–366` and `Tools/usb_matrix.ps1:112–140` independently check both drift rules. For six consecutive means of 50 samples each, strictly increasing means fail. Two adjacent later means both more than 5 ms above the first also fail. A rise of exactly 5 ms alone is allowed. A single time ≥180 ms fails. The 16 PowerShell fixtures include incomplete traces, warm start, threshold equality, isolated and sustained excursions, monotonic rise, plateau, missing checkpoints, spills, cadence and buffer failures.

## 8. Windows verification and release gates

All ten commands below exited 0 from the repository root. Dependencies include Zig 0.14.1, Python with the existing numerical and parsing packages, Git history containing Build 16, Git Bash, native Windows PowerShell 5.1, PowerShell 7 and PSScriptAnalyzer 1.25.0. The strict RAW replay requires the local SOF3 decoder and six original DNGs. Missing inputs fail the run. Neither originals nor executables belong in the commit.

```powershell
$env:PYTHONDONTWRITEBYTECODE = '1'
$env:ZIG = Join-Path $env:TEMP 'lr6tools\ziglang\zig.exe'
python -B Tests/phase2_host.py
python -B Tests/highlights.py
python -B Tests/build12_host.py
python -B Tests/build12_clang.py
python -B Tests/build12_windows.py
python -B Tests/build13_host.py
python -B Tests/build14_host.py
python -B Tests/build15_host.py
python -B Tests/build16_host.py
python -B Tests/build17_host.py
```

| Tests | Final host result |
| --- | --- |
| Phase 2 and highlights | Numerical vectors, corruption, signed dark values, chromatic transients and tone separation passed. |
| Build 12 host, Clang and Windows | FIFO, overload and memory models, ABI, shader arithmetic, 57 Swift syntax trees, 20 compute pipeline names, versions, YAML, Bash, asset and binding checks passed. |
| Builds 13 and 14 | Bayer, highlight, dark gain, slanted neutral edge, genuine purple, saturated fringe, Ultra-Wide and transfer controls passed. |
| Builds 15 and 16 | Two-lens registration and pyramid controls, gyro tail, reciprocal and drift checks, checkpoint accounting and PQ profile validation passed. |
| Build 17 | The numerical results above, six mandatory RAW replays and both offline PowerShell editions passed. |

`Tests/build17_host.py:185–202` runs `powershell.exe -NoProfile -File Tests/MatrixChecks.ps1`, `powershell.exe -NoProfile -File Tests/CollectorChecks.ps1` and `powershell.exe -NoProfile -File Tests/Build17Checks.ps1` with a fresh temporary `LR_OFFLINE_DIR`, then repeats with `pwsh`. Windows PowerShell 5.1.26100.8115 and PowerShell 7.7.0 each passed the 148-entry legacy parser, 206-entry simulated default matrix and collector fixtures. Earlier the Python child inherited PowerShell 7 module paths, hiding `Get-FileHash` from 5.1. The runner now lets each shell initialize its own paths. The analyzer can be installed normally or under `$env:TEMP\lr6tools\PSScriptAnalyzer`. Parsing and `Invoke-ScriptAnalyzer` returned zero findings on both production PowerShell files and all three PowerShell tests.

**Static review.** `project.yml:17–29,34–55` includes the production directories and bridging header. Swift 6.0, complete strict concurrency, warnings as errors, `-Werror`, safe Metal math, `MTL_FAST_MATH=NO` and `-fno-fast-math` are retained. Main-actor UI attachment publishes immutable layer snapshots. Health uses locks, camera measurement uses its serial queue and display has one bounded outstanding buffer. GPU completion handlers release permits on command failures. Deferred disk work keeps snapshot ownership until it finishes. Static threadgroup arrays use 8,736 bytes for Bayer, 7,140 for pyramid downsampling, 736 for the solver and 128 for its quality reduction. The new gather uses no threadgroup storage. The runtime cache checks the 32,768-byte limit. Sampling remains confined to half-precision viewfinder textures. Float32 textures use integer reads. Windows syntax and host translations cannot check Apple SDK actor annotations, native shader compilation, pipeline residency or actual presentation.

## Required after Codemagic and sideloading

First require a successful native Apple build, Swift tests and the unsigned 2.0.2 (17) IPA. Verify that exact build on the phone. In native Windows PowerShell 5.1 from the repository root, with the phone unlocked and a lit moving target in view, run the following commands separately.

```powershell
.\Tools\usb_test.ps1 -Mode suite
.\Tools\usb_test.ps1 -Mode full_matrix
```

1. **Visible preview.** Require new live completions with zero drawable allocation failures, fresh populated Luma and recorded visible motion after cold launch, aspect and scope changes, 1× → 0.5× → 1×, Long Exp entry, developing view and exit, both landscape rotations and Control Center dismissal. Check Off before switching back to Luma. A black or frozen view or missing observation keeps P0 open.
2. **Originals.** Confirm daylight clipping and ISO ≤125 on Wide, then a dim Wide DNG with recorded ISO ≥2000. Run `python -B Tests/build17_raw.py "<daylight.dng>" "<dim.dng>"` with the two pulled paths. Require each signed green and luminance result within ±0.11%. Check the six 5 fps ISO 35 locks, pinned gain, exposure drift and full-duty cases.
3. **Physical measurements.** Require both independent USB pans and manual Diagnostics Probe 3 to display both seven-second sweeps without stalls. Check each lens's counts, gates, agreement, live motion and calibration persistence. Run covered Probe 6 followed by the DC flat without changing sessions. Confirm no false fits and inspect any dark-pair rejection before revisiting bounds.
4. **A16.** Run both 60 s USB stress captures with a recorded nominal start at or below 32 °C, normal preview and registration. Require 1,800/1,800, 300/300 unrounded times strictly below 180 ms including snapshots at frames 150 and 1,050, both drift tests, no cadence drop, no spills or buffer starvation and no shutter coverage loss. Target cold ≤160 ms and measure the requested 35–50 ms or larger Trails saving against the 190.41 ms baseline. Record means, p95, maximum, thermal changes, queue depth, PTS gaps, registration residuals and memory. Verify production 60 s still selects 10 fps.
5. **Recovery and memory.** Verify interruption 120/120, kill 150/150, clean borders, actual checkpoint and spill bytes, write duration and MetricKit. Require idle below 300,000,000 bytes, peak below 1,450 MiB, zero new crashes and no regression in allocation failures.
6. **Build 16 controls.** Compare Permanent Trails from frame one, Decay, Water and Crowds against the same scenes. Preserve 11/11 valid gain-map containers and PQ metadata, neutral highlights and protected interior shadows. Report literal bright-edge and seam behavior separately. Compare daylight Bulb blocking, 5 s and bracket caps, calibrated 30 s duty of 92.52%, all 33 reference boundaries ≤1,370 ms, zero `-11800` and no meter stalls. Check silent RAW scopes, unchanged Photos asset count, frozen camera layout, RAW Zebras, “Share original” and AgX Natural.

Delivery stops at the verified GitHub push. No CI polling, sideload, real USB session or personal Photos operation is part of this Windows run.
