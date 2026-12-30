# LumenRaw 2.0.2 · Build 13 verification

## Device evidence before edits

The smoke run in local `TestResults/20261231-014242-133` used Build 12 at `bda49c7`. The phone reported iPhone15,5, iOS 27.3.1 (24C101). Ten of eleven steps passed. The smoke probe array was empty. For optical coefficients the checks also use earlier Probe 6 records in `20261230-025103-444`. No captured images are included here.

| Build 12 measurement | Result |
| --- | --- |
| Light Trails, 3 seconds | 87 of 90 frames. No AVFoundation drops or OutOfBuffers. Four spills, peak queue nine, then 30 to 15 fps. |
| Trails GPU | 14 complete batches of six and a final three. 3046.294 ms total over 3106.42 ms, 203.086 ms mean including tail, 228.474 ms maximum. The complete batch budget at 30 fps is 200 ms. |
| Motion Smooth | 90 of 90, no spills or drops, about 2588 ms GPU, 981.69 MiB peak. |
| Peak and idle | Trails 1176.16 MiB versus 1450 MiB. Wide Flat idle 219.220264 decimal MB versus 300 MB. Both passed. |
| RAW Bulb | Three frames each on Auto and ISO 35. EXIF 1 s at ISO 40 and 32 respectively. Peak about 897 and 929 MiB. Word-to-DNG scale 0.25. |
| Other diagnostics | Trails failed the HDR metadata round trip and fell back to Main10 SDR. The seven historical crash reports were for Build 2. |

### Where the Bulb time went

In a prior Build 12 session on the phone, 60 one-second frames at ISO 250 took 239.184 s, giving 25.1% duty. The 0.8 s preview reading does not specify the exposure of the manual still bracket. The minimum, median and maximum completion intervals were 3997, 4000 and 4004 ms. RAW inspection started about 57 ms after completion. The pre-stack EXIF event followed about 19 ms later, 66–83 ms after completion overall. The remaining median interval was about 3924 ms.

On the new three-frame Auto bracket, settle took 111.68 ms. From the lock log at 20:13:41.266 UTC, the final delegate callback arrived at 20:13:44.547 (+3281 ms). DNG inspection started 64 ms after that callback. The three pre-stack events followed at +84, +178 and +256 ms. Display scaling was logged at +549 ms, including resolve and camera recovery. The whole smoke step took 4.558 s. Sensor timestamps were separated by 1.000206 and 1.000210 s on Auto and 1.000215 and 1.000217 s on ISO 35.

Build 12 forced a fresh single-frame request on every iteration at 60 seconds and above or in open Bulb. The short bracket demonstrates that the sensor can maintain one-second spacing within a request. The prior logs do not separate rearm, trigger, shutter callbacks, GPU completion, checkpoint and preview within the 3924 ms interval. The HUD GPU figure cannot identify those delays. Build 13 adds request IDs, sensor time, delegate events, submission, GPU duration, preview and checkpoint logs for direct measurement.

Build 13 caps the bracket at four and honors the device maximum. One acquiring bracket may overlap consumption of the last delivered bracket under nominal pressure. Reduced pressure headroom switches capture to serial groups of at most two. Dark calibration uses five observations. This bounds retention at eight RAW photos and leaves one capture delegate active. The RAW preview recovery deadline is now 3.2 s after long-session recovery errors at 1.2 s.

For 60 frames with 100 ms processing per frame, a four-frame schedule models 105.4 s at three seconds of overhead per request and 64.9 s at 300 ms. Those correspond to 56.9% and 92.4% duty. Neither is a measured Build 13 speed.

### HDR shadow evidence and fix

The original long-exposure HEIC matched the saved timestamp. Decoding its base and gain planes showed ISO gain-map base headroom 0, alternate headroom 1.086136 EV, maximum encoded gain +12.224 EV, gamma 1 and offsets about 0.00001. Of 9,782,048 base pixels at luma codes 0 through 9, 3,228,529 carried encoded gain above 4×. The 95th percentile gain-plane code there was 249. The encoded maximum is roughly 4784×. Display headroom and Apple Photos determine actual playback.

Build 12 paired an independently tone-mapped SDR base with signed linear P3 sums. A tiny denominator in that pair can produce large ratios even with finite inputs. The file establishes the shadow gain error. It cannot establish the presence of NaNs in the original GPU allocation.

The new export shader derives the linear companion from the same rendered P3 base using one finite scalar gain per pixel. Gain is one below linear base luminance 0.25, ramps smoothly through 0.75, and cannot exceed eight. The signed accumulation and retry payload stay intact. The optional half-float companion costs up to 93.02 MiB. Existing memory and metadata fallback checks still apply. The bound is on shader outputs before Core Image encoding. Physical HEIC round-trip and OLED playback remain to be checked.

## Numerical checks and design decisions

Run `python -B Tests/phase2_host.py`, `python -B Tests/build12_host.py` and `python -B Tests/build13_host.py` from the root. The last needs NumPy and clang++ or a ZIG environment variable pointing to Zig. It extracts production shader arithmetic into a temporary Clang vector harness with strict floating point, disabled contraction and warnings as errors. The host supplies texture reads and dispatch loops. Apple shader compilation and Swift execution are separate checks in `Tests/run.sh`.

| Test | Host result |
| --- | --- |
| 4032 × 3024 pre-demosaic opposed reconstruction | Unclipped patch retained 99.998% of channel spread. The green-only clip gave balanced camera RGB (1.200028, 1.022859, 0.864045), preserving distinct red and blue. |
| Neutral and chromatic edges | Maximum neutral error 5.59e-9 across the tested slants and ISO mixes. Minimum seam red 0.699877 against 0.70, including both CFA orders and both edge phases. |
| Noisy uniform field | Green interpolation RMSE 0.015522 for RCD and 0.012691 for DLMMSE with stationary green pooling, a 1.75 dB improvement. The crossover runs from ISO 400 to 800. Two 26 × 26 FP32 tiles use 5408 bytes. |
| OpcodeList3 | The measured Ultra Wide reciprocal polynomial gives +8.12 px at radius 0.5 and −262.41 px at radius 1. Clamping the 4 × 4 cubic result to the central 2 × 2 range reduced checkerboard overshoot from 0.159118 to zero. |
| Vignette | Wide +1.992684 EV and Ultra Wide +2.548531 EV at full correction. Smooth log-ISO strength runs from 1 at ISO 200 to 0.5 at 1600, giving respective corner gains of 2.48988× and 3.42519× at high ISO. |
| Natural, Natural-Soft, Classic Chrome | Natural encoded black 0, V(0.001) 0.001850 and V(0.18) 0.502434 at zero noise. Soft and Chrome mid-gray 0.487777 and 0.489241. The P3 matrix pair inverts within 1e-6. All tested primaries retain their dominant channel. |
| DNG section 6 | The Ultra Wide neutral gave 4532.07 K, matrix weight 0.659358, about 6 K below the audit estimate. Independent bisection agreed with the Robertson fixed point within 0.001 K using the same locus. This checks numerical convergence, independent of scene ground truth. |
| Red-dominant shadow stress | 12 MP including negative channels, infinities, NaNs and highlights. Finite, nonnegative paired output, unit shadow gain, maximum 8×. Wide DNG green noise coefficients S = 0.000462403, O = 1.04298e-6. |

The fresh dim-room Wide DNG peaked at code 1975 and contained no green-only clipped quads. The earlier daylight Wide DNG in `20261230-133628-593` provided 106,368 such quads. Sampling their upper-left sites after host reconstruction gave median camera RGB spread 0.06282 and median (R+B)/2 − G of 0.004626. This checks retention of color variation. Ground-truth hue and missing sensor samples cannot be recovered from a clipped file.

The short Trails queue adds three frame slots (52.33 MiB). The simulated three-second run with every batch at 228.474 ms used ten RAM tickets without spilling. Sustained overload can still spill and reduce cadence. With a conservative starting footprint of 311,118,000 bytes, the modeled Trails and maximum RAW reservations bring totals to about 1430 and 1432 MiB. These are allocation estimates. Peak, idle, dropped frames and thermal behavior require a Build 13 device run.

## Camera and lab controls

The existing drawer and HUD positions are retained. RAW zebras and scopes use unsaved 12 MP PRO stills with a 504 × 378 grid of sampled CFA cells. An amber stripe marks the safe threshold and white marks clipping. Wide safe/clip are 0.78353/0.83354 and Ultra Wide 0.82453/0.87716. The meter waits 850 ms between completed readings. It can interrupt preview or produce shutter sounds. A sampled grid can miss tiny highlights. ETTR uses the 99.9th percentile with a quarter-stop guard, pins manual exposure and verifies it in up to five readings.

In Diagnostics, run pass 7 with both lenses capped, then pass 2 on a uniform flicker-free DC LED diffuser in the same session. Probe 5 uses 16 dark pairs per ISO from 15 µs to 1 ms, four independent CFA phases, pair-mean MAD rejection and half the variance of differences. Eight flat levels support a weighted photon-transfer fit with the measured dark intercept. Both same-color lag-one correlations must have magnitude at most 0.05. A read-noise decrease of at least 25% with normalized green sensitivity within 10% flags a candidate for independent repetition. Uncontrolled USB scenes are inconclusive. No DCG badge is enabled.

Windows checks covered 53 Swift syntax trees, 22 compute pipeline names, changed bindings, half-only preview sampling, C ABI execution and ARM64 layout, project settings, plist and workflow versions. Native Swift type checking, Metal compilation, actual capture cadence, thermal limits, controlled PTC measurements and Photos playback remain unverified for Build 13.
