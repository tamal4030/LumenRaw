# LumenRaw 2.0.2 Build 14

Base `dc98099`. This report separates saved iPhone15,5 measurements from Windows tests of the new code. The phone still ran Build 13 during development. No Build 14 Apple compilation or on-device measurements are claimed.

## Capture

The saved manual trace in `20261231-030937-259` shows four successful exposures at 94.18% duty. Request 41 followed request 40 by about 1 ms with GPU work still outstanding. The singleton tail delivered an invalid timestamp about 17 ms later. The delegate discarded the NSError, so the precise AVFoundation rejection reason cannot be recovered. The old abort path attempted a non-diagnostic checkpoint. The trace proves a failed capture but cannot prove loss of every recoverable frame.

Build 14 logs the NSError first and excludes invalid timestamps. One bounded FIFO consumer integrates frames during each bracket. The camera waits for the terminal delegate, drained consumer and output readiness before rearming. Five seconds uses 3+2, nine uses 4+3+2. There is no fixed sleep between ready requests. Partial capture after a camera error or normal stop uses the completed count for export. Explicit discard, interruption, failed GPU writes and incomplete dark calibration retain their separate handling. Only one bracket plus transfer storage is budgeted. The Windows model injects a stop at each prefix through 600 s and during open runs. Swift host tests also exercise the production planner.

Both recorded inventories select the measured index 54 by capability. Synthetic inventories exercise reordered, missing, short-exposure, binned and wrong-rate alternatives. The Wide route prefers a matching 48 MP still capability. Session startup still confirms Bayer support.

## Optical replay

Strict Clang executed the shader arithmetic on three previously saved 4032 × 3024 Wide DNGs. Decoding used the file white balance, noise coefficients, ISO and BGGR phase, subtracting 528 and dividing by 3567. The replay measures demosaic in camera coordinates with an identity transform for the luminance projection. The 160 × 160 patch begins at (1800,1500). Values are signed percent differences between green at red/blue and measured green sites.

| Saved run | DNG ISO | B13 patch | B14 patch | B13 whole | B14 whole |
| --- | ---: | ---: | ---: | ---: | ---: |
| 030846-598 | 1250 | −1.2334 | −0.0059 | −1.1236 | −0.0034 |
| 030937-259 | 640 | −0.5311 | −0.0863 | −0.4109 | −0.0066 |
| 032440-398 | 1250 | −1.6326 | −0.0185 | −1.2007 | −0.0021 |

DNG EXIF ISO is rounded differently from the live readings. AVFoundation packs the measured 14-bit camera words at 0.25 DNG scale. The saved native DNG has a 12-bit coded range in a 16-bit container. Its strips are preserved, so replay cannot recover the original two low bits. The audit’s exact patch statistic is not assumed.

Using the four-green mean and WB-scaled variance alone left some patches over 0.11%. The stationary interpolation now blends over 7–14 standard deviations with symmetric differences at the noise floor and independent support for a neutral step. A narrower 6–12 transition left the ISO 640 patch at −0.130%. A wider support check prevents false color near edges. The two-pass 11-tap binomial has equal mass on each parity. Reusing 416 horizontal pairs reduces horizontal tap evaluations from 30,976 to 4,576 per fully active 16 × 16 group. Scratch is 8,736 bytes. The correction and clip-adjacent purple mask preserve transformed P3 luminance.

The seeded 12 MP test measures the median absolute residual against four axial neighbors on R−G and B−G. With identical synthetic inputs the Build 12 full-weight Wide 5×5 estimator gives 0.000492 / 0.000486, Build 13 gives 0.000877 / 0.000867, and Build 14 gives 0.000162 / 0.000160. The chroma pass changes linear luminance by at most 7.46 × 10⁻⁹. Both CFA phases pass the slanted edge, isolated purple and saturated-edge checks. The Build 12 estimator comparison isolates filter support. It does not reproduce the full older rendering pipeline. On saved rendered TIFF interiors the same residual was 0.001015 / 0.001579 on Build 12 and 0.012947 / 0.018730 on Build 13. Those are different scenes and processing stages. No new rendered-device ratio is inferred.

## Trails and export

Saved Build 13 six-frame Trails means were 195.849, 208.759 and 208.111 ms. The reports lacked the individual samples needed for p95. The 420f path now caches 10 × 10 UV samples per observation. An aligned group uses a warp prediction solely for cache placement. It retains the full per-pixel inverse warp, FP32 fractions, clamped support, optical skirt and direct miss path. A six-frame group issues 600 initial UV reads versus 6,144 direct taps before misses or skirt reads. The cache uses 4,848 bytes. A 12 MP warped-coordinate test includes 182,386 per-axis misses. Strict Clang also checks all six cache slices and compares fused state updates with scalar reference dispatches. IC-LK reduces its 46 columns in parallel in the original summation order. Read counts do not predict Apple8 execution time.

The Metal master carries gain in its skip-last component. Signed scene P3 luminance must exceed one at the applied scale. SDR requires no companion and no preliminary HEIC encode. This removes the 93.023 MiB full-resolution HDR allocation. An eligible scene can allocate two 23.256 MiB half-size brightness planes. Linear radiance pooling protects an entire 2×2 block if any pixel lies on the unit-gain shadow floor. Core Image derives the ISO map from the pair using the same context as final encoding. Generated maps must meet the 0.15 EV gate before attachment and after round trip. Crops use half of the actual output dimensions. Opt-in 48 MP ISP preservation requires matching source dimensions and validated headroom. LONG EXP tags use the locked aperture, exposure, ISO, bias and WB with measured iPhone15,5 focal specifications. The zero-copy inspector validates the measured Apple item associations and versioned extent. Unsupported profiles are rejected.

## Lifecycle and removals

- Removed user capture and encoding paths for TIFF and JPEG, the Flat look and shader, their encoder probes and obsolete USB outputs. Diagnostics use native DNG, Main10 HEIC and PNG previews. The collector still accepts old manifests. Share passes the original. TIFF directory handling remains essential for DNG and EXIF.
- Removed the unused no-report StillDeveloping wrapper, the bracket overlap path, full-size HDR scratch, separate peak scan, redundant export context, per-shot command queues, full-file HEIF array copy and pre-tone look comparison. Removed unused video linearization kernels and moved the two single-step dispatch wrappers into the Clang test oracle. The app loads 18 referenced compute kernels.
- Capture and review check process footprint, incremental surfaces, thermal state and available memory. Review waits for actual session release and idle export. The share controller retains a file lease through completion. Request IDs allow cancellation of Photos downloads even during registration. Startup sweeps app-named UUID files. Warning observers flush preview caches. The launch thread installs the signal stack before ABI checks. The serial log writer owns the handles.
- The original DNG reader already supported DOUBLE. The dark master already kept all non-padding bits and the obsolete shoulder was absent. No replacement was needed for those findings. Phase 3 and 4 changes are specification updates only.

## Verification boundary

Run `python -B Tests/build14_host.py` from the root with NumPy and Clang or `ZIG`. Companion suites are `phase2_host.py`, `build12_host.py`, `build12_clang.py`, `build13_host.py` and `build12_windows.py`. Windows checked Swift syntax, bindings, build settings, plist, scripts, assets, C ABI, CRC and strict extracted arithmetic. Apple ARM64 C object compilation covers the crash handlers. Swift isolation was reviewed at the capture stream, task cancellation, command completion, Photos handlers and synchronous ImageIO boundaries. Apple SDK type checking, native Metal compilation and execution of the Swift fixtures require an Apple host.

Hardware acceptance remains open for five-second and longer bracket continuity, duty, zero OutOfBuffers, six-frame Trails p95 below 180 ms, idle below 300,000,000 bytes, peak below 1,450 MiB, EXIF and Main10 round trips, half-resolution EDR and shadow appearance, review sharing and iCloud cancellation. Diagnostic `capture.batchMS` contains raw durations in milliseconds. A daylight block leaves Bulb unverified. No Phase 3 or Phase 4 processing or layout changes are included.
