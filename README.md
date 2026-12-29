# LumenRaw · Phase 1.3

A single-shot manual camera for iPhone 15 Plus. The app targets arm64 iOS 27.0 and the measured configuration is iPhone15,5 on iOS 27.3. The device report stays local. No increased memory entitlement, third-party runtime, network service or multi-frame mode is required.

## Shooting

- Start on **1× · 12 MP · RAW**. Use the top-left menu for 48 MP processed capture on Wide and the top-right menu for a single output format. Changing to Ultra Wide restores 12 MP. If RAW was selected, switching to 48 MP selects HEIC.
- Open Camera tools for guides, exposure and focus aids, histogram type, geotagging, crop and Hardware Diagnostics. The grid follows the chosen crop. Dimmed regions remain visible in the 4:3 viewfinder.
- Choose **Zero Process Look** in Camera tools for 12 MP TIFF, HEIC or JPEG. **Natural** opens deep shadows, rolls off highlights earlier and adds up to 7% vibrance to muted colors. **Flat** keeps shadows and midtones linear for grading. Both protect clipped highlights. The selector is disabled for native DNG and 48 MP processed shots.
- Tap a parameter and drag its scale. S and ISO have separate Auto settings. With one pinned, the meter adjusts the other using fresh frames and your EV target. Both manual disables EV. Automatic shutter can go past 1/30 s in ISO priority, up to the format limit. The preview slows to match long exposures. Temperature and tint share one Auto setting.
- On Wide, tap to focus and meter. Hold for a one-shot AE/AF lock. This returns S, ISO and focus to automatic measurement at the selected point. The yellow lock indicator and haptic confirm both locks. Tap again or adjust a parameter to release. Manual focus starts from the measured position. Its 0.00–1.00 scale gives finer control near the far end. Drag for a live 2.5× loupe at the last tap or the centre.
- Red peaking on Wide has three modes. Off also disables the loupe overlay. Auto shows edges while dragging focus. On keeps them visible. The loupe fades shortly after release. These aids never change the saved photo.
- In either landscape orientation, the full-height 4:3 finder sits between the format, lens and tool controls on the left and exposure, focus, timer and shutter controls on the right.
- The timer supports Off, 3, 5 and 10 seconds. Press either hardware shutter or the screen shutter to start or cancel it. Tapping the countdown also cancels it. The shutter indicates when one image is being captured and saved.
- Photos read/write permission enables automatic album creation and review. Limited access supports the app's own albums. Location is opt-in. Fixes older than 15 seconds, invalid or less accurate than 100 m are omitted, and the camera indicates a missing fix. A shot with a usable fix includes file GPS and a Photos location. Sharing sends the original, including any GPS.
- Open the thumbnail for the latest 100 album images. Swipe when fitted, double-tap for pixel inspection, pinch and pan, or use the paging arrows. Info shows the full decoded image histogram and capture details. Delete uses the system Photos confirmation.

## Capture and export

| Physical camera | Full-range format 54 | ISO | Focus | Native Bayer | Still dimensions |
| --- | --- | --- | --- | --- | --- |
| Wide | 4032 × 3024 · 1–30 FPS | 35–7840 | Auto and manual | bgg4 · BGGR | 4032 × 3024 or 8064 × 6048 |
| Ultra Wide | 4032 × 3024 · 1–30 FPS | 18–1728 | Fixed | rgg4 · RGGB | 4032 × 3024 |

Both cameras support 15 µs to 1 s and gains up to 4. The viewfinder requests 30 FPS. Exposures longer than 1/30 s extend the frame interval. The session actor validates the profile and connected RAW type. A separate video queue renders the full-range 420f planes to a BGRA8 MTKView with at most three frames in flight. Preview aids reflect the live video feed. The sampled live histogram runs every third delivered frame.

- **RAW** starts with AVFoundation's native Bayer DNG. The metadata editor appends TIFF directories and redirects their offsets, preserving strips, tiles and maker data. DefaultCropOrigin and DefaultCropSize are relative to ActiveArea. Readers can ignore the suggested crop.
- **12 MP rendered files** use the same Bayer capture. The developer checks the CFA phase and, for supported strips or tiles, compares sensor words against nonzero DNG codes at the same active coordinates. Metal subtracts each site's black level before applying inverse AsShotNeutral gains normalized to a minimum of one. It reconstructs directional green and interpolates color differences. Forward matrices or inverse color matrices map the camera data to XYZ. Bradford adaptation to D65, linear Display P3, a luminance shoulder with joint chroma compression and one display transfer curve produce the 16-bit master. The pre-gain highlight mask reaches full strength at the calibrated physical ceiling, about 85.45% on Wide and 89.26% on Ultra Wide for black 528 and white 4095. A local guard neutralizes clipped color after white balance. No sharpening is applied. Missing essential calibration fails explicitly.
- **48 MP** uses the processed Wide capture. The exporter checks the camera HEIC for ISO and Apple HDR gain maps. For uncropped HDR HEIC, it keeps the native encoding and bit depth when orientation and GPS match. Cropped HEIC and JPEG carry the corresponding region of the original map. The exporter reopens the file to verify map presence and dimensions. If the camera supplies no map, the output remains SDR. Manual exposure uses speed priority to preserve the chosen settings. The exporter crops and tags the delivered ISP image even if it is smaller than requested. The 12 MP fallback pill appears after import. A size reduction alone cannot establish why the ISP chose that resolution. There is no 48 MP RAW or ProRAW option.
- ImageIO writes a physically cropped P3 image to a temporary URL. TIFF requests 16-bit LZW, re-encoded HEIC uses RGB10 at quality 0.95 and JPEG uses quality 1. Actual sizes depend on scene detail and noise. The writer checks dimensions and depth or compression for the precision formats. Photos imports a single resource. The temporary file is removed at completion.
- At capture and before large renders the app checks thermal pressure and live process headroom against the probe's 12 bytes per pixel plus 768 MiB budget. The measured 3,181,951,184 bytes of available memory were a snapshot. The standard entitlement is used.

## Error & Crash Logs

Open Camera tools → Error & Crash Logs. An orange dot marks a crash recovered from the preceding launch. Crash reports appear first. Copy and Share use the selected filter. Clear removes every retained report and log after confirmation.

App events are mirrored to the unified log and two rolling 256 KiB UTF-8 files under `Application Support/LumenRaw/logs/`. The console retains the latest 1,000 events and five crash reports. The export entries give sensor statistics, DNG calibration, linear P3 samples before the highlight shoulder, file size and timing. Native DNG saves report a sampled 2×2 cell estimate and bypass the renderer. Inspect reports before sharing because they may include device details, exception reasons and file paths.

An uncaught Objective-C exception records its name, reason and symbolic stack. Fatal signals record the signal name through a pre-opened descriptor, then restore normal fatal termination. These local reports are best effort. A force quit, memory termination or power loss may leave no report.

## Build and validation

Version 1.3.0 is build 5. Codemagic runs `bash Tests/run.sh` on the macOS host before Xcode. The tests cover capture plans, exposure transitions, DNG tags, Bayer normalization, P3 color, log persistence, both landscape transforms, a 4224 × 3024 Ultra Wide fixture, highlight ramps, gain-map cropping and all five fatal signals in isolated child processes. Hosts with a Metal device also run the production demosaic kernels on padded frames and dark edges. Swift 6 complete concurrency and warnings as errors are enabled. XcodeGen reads `project.yml`. The unsigned arm64 build verifies the executable, icon catalog, Metal library and IPA structure.

The Codemagic M2 workflow listens for pushes to main through the repository webhook. It checks for Xcode 27 and packages a Release build. Download the unsigned LumenRaw.ipa and sign it for the target device. No signing credentials are stored in the project.

### Physical acceptance checks

1. Launch cold, switch lenses repeatedly, interrupt and resume, and open and close Hardware Diagnostics. Inspect preview orientation, tap coordinates and the frame interval with Instruments. Check GPU and memory pressure during a sequence of 48 MP TIFF shots.
2. Check all three timer delays with both shutter inputs. Cancel mid-countdown and background the app. Test manual focus on Wide, fixed focus on Ultra Wide, both exposure priority modes and WB extremes.
3. Shoot a color chart, fine detail and gray steps under tungsten and daylight. Compare DNG sensor layout, color, highlight response, corners, crop and rotation to the rendered outputs on both lenses. Inspect the files with ExifTool and a HEIF bitstream inspector. The Phase 0 HEIC check covered 8-bit SDR only.
4. Photograph a bright window and adjacent dark trim with both lenses and both looks. Check for neutral highlights and intact shadow detail. Confirm Ultra Wide logs show an active DNG origin of 96,0 on the measured frame and a scale of 0.25.
5. Compare 48 MP HEIC and JPEG in all four ratios on an HDR display. Check the captured and exported map logs, highlight alignment, orientation and optional GPS. Include a shot without an ISP map.
6. Check one Photos asset per successful shutter, album creation, denied access, location on/off and stale fixes. Test original sharing, full-resolution zoom, histogram, deletion and cloud-only originals. The device report alone does not establish frame pacing, 10-bit encoder behavior or any of these end-to-end results.

## Hardware Diagnostics

Run the preserved Phase 0 probe from Camera tools on a stable surface. After a two-second settle and 750 ms warm-up, it measures three seconds of motion, inspects each rear camera, then checks Metal and the encoders. Copy or share the resulting JSON before closing. A probe captures no pictures. The camera session is released during diagnostics and review.

## How to read schema 1

| JSON section | What to check |
| --- | --- |
| `system` | Machine identifier, iOS version and build description, physical RAM, thermal state, low power mode and live process headroom in bytes. [Process headroom](https://developer.apple.com/documentation/os/os_proc_available_memory) can change during a run. |
| `cameras[].device` | Focus lock, custom lens position, autofocus modes, manual exposure, WB lock, custom gains and max WB gain. A lock alone does not establish manual focusing. Use the custom position flag for a future focus slider. |
| `cameras[].device.formats[]` | Each index preserves video size, subtype, frame-rate ranges, ISO limits, exposure limits in seconds, and **all** supported maximum still sizes. Nominal 12, 24 and 48 MP bins use exact pixel counts. `has12MP` and `has48MP` describe advertised dimensions only. `activeFormat` identifies the actual photo-session selection. |
| `cameras[].photoOutput` | RAW codes and Bayer/ProRAW classifications are read with a [connected photo output](https://developer.apple.com/documentation/avfoundation/avcapturephotooutput/availablerawphotopixelformattypes-9t9k5). The probe uses the [photo preset](https://developer.apple.com/videos/play/wwdc2026/304/), requests quality and the largest supported active dimensions, and records both the default and configured quality ceiling. This configuration is separate from the per-format inventory. A 48 MP listing does not imply 48 MP Bayer RAW. |
| `motion` | [Core Motion device motion](https://developer.apple.com/documentation/coremotion/getting-processed-device-motion-data) provides bias-corrected rotation in rad/s and gravity-removed acceleration in g. Statistics use Euclidean magnitudes, sampled at a requested 100 Hz. Gaps over 100 ms or rates under 80 Hz are marked sparse. Timeout is eight seconds. |
| `metal` | Real buffer and working-set values, threadgroup limits, command queue and compute encoder creation, float32 filtering, tier and texture allocation checks. The [Apple8 limit](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf) is checked with separate 16,384 × 1 and 1 × 16,384 R32Float textures. This does not allocate a full square texture. Separate read and write usage differs from single-argument shader read/write support. No numerical kernel runs. |
| `encoders.destinations[]` | ImageIO [advertised destination UTIs](https://developer.apple.com/documentation/imageio/cgimagedestinationcopytypeidentifiers()) and destination creation for HEIC, JPEG, TIFF and Adobe DNG. A UTI does not establish 16-bit precision, losslessness or valid Linear DNG metadata. |

If permission, a lens, a stream or a connection is unavailable, the affected status explains why. Optional unmeasured values are omitted from JSON. An empty RAW array on a connected output describes that particular configuration. Unsupported and untested are different results.

## High-resolution HEIC checks

`encoders.heicTests[]` covers 4,032 × 3,024 as a control, 11,520 × 8,640 near 100 MP, 12,000 × 9,000 for a 12K edge and 16,384 × 12,288 near 200 MP. Each size has two independent checks.

- VideoToolbox attempts to create an HEVC compression session with [hardware acceleration required](https://developer.apple.com/documentation/videotoolbox/kvtvideoencoderspecification_requirehardwareacceleratedvideoencoder). The report records creation and the raw OSStatus. This probes session admission without compressing a video frame. Resources may be busy. Missing hardware fields mean pressure prevented the attempt.
- ImageIO writes a synthetic 8-bit sRGB HEIC at quality 0.95. A direct data provider supplies neutral pixels on demand. The probe finalizes the file, reopens it, verifies the HEIC type and dimensions, then reads the primary item from the HEIF metadata. No full bitmap is decoded for verification. The encoded data is discarded after each check.

| Result | Phase 4 implication |
| --- | --- |
| `verified` with `grid` | ImageIO produced a tiled primary image itself. A custom HEIF muxer may be unnecessary for this path. |
| `verified` with `hvc1` | The primary item is a single HEVC-coded image. |
| `verified` without a recognized item | The dimensions round-tripped. The internal layout remains unknown. |
| Failed, mismatched or skipped | Inspect the control, OSStatus, thermal state and byte budget. Repeat on a cool device before deciding that a custom writer is needed. |

The large writes run serially with an autorelease pool per size. The app skips them under serious or critical thermal pressure or when process headroom is below 12 bytes per pixel plus 768 MiB. This estimate cannot guarantee immunity from memory termination. ImageIO controls its own internal buffers and does not identify which encoder performed a given write. A flat SDR sample cannot validate real-world peak usage, 10-bit HEIC, HDR, gain maps or full-resolution decode.
