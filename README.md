# LumenRaw · Phase 0

An iPhone hardware and sensor probe for the iPhone 15 Plus. The project targets iOS 27.0 on arm64, with iOS 27.3 or later as the intended test environment. All reported capabilities come from the running device or a documented Metal family limit. The app contains no camera viewfinder, shutter, processing pipeline, shaders, account system or network client.

## Manual Release build on Codemagic

After pushing to `main`, open LumenRaw in Codemagic, select **Start new build**, choose `main` and **Build unsigned LumenRaw IPA**, then start the build. Download `LumenRaw.ipa` from the build artifacts and sign it with Sideloadly or SideStore.

Codemagic uses an M2 Mac mini with a 30-minute limit. Builds are manual only. The workflow checks that `latest` supplies Xcode 27.x and the iPhoneOS 27.x SDK before installing tools or compiling.

## GitHub Actions fallback from Windows

The source ZIP expands directly into a repository root. Keep the hidden `.github` folder. If you use the prepared workspace, it already has a new local `main` branch. If you extracted into an empty folder, run `git init -b main` there first.

With an empty GitHub repository configured as `origin`, run these commands in PowerShell from the project root.

```powershell
git add .
git status --short
git commit -m "Build LumenRaw Phase 0 hardware probe"
git push -u origin main
```

If the remote is missing, use `git remote add origin <your-repository-URL>` with your own URL before pushing. For an existing repository with history, copy these files into its checkout and use its usual commit workflow.

1. Open **Actions → Build unsigned LumenRaw IPA**. A push to `main` builds Release. **Run workflow** also offers Debug.
2. The [Apple Silicon runner](https://docs.github.com/en/actions/how-tos/write-workflows/choose-where-workflows-run/choose-the-runner-for-a-job) checks Xcode 27 and the active iPhoneOS 27 SDK, uses Homebrew for [XcodeGen](https://github.com/yonaskolb/XcodeGen), and generates the project and shared scheme. The small Swift host suite runs before the unsigned device build.
3. Download **LumenRaw.ipa** from the successful run. [Artifact upload](https://github.com/actions/upload-artifact) uses single-file mode. The IPA already contains `Payload/LumenRaw.app`. You can compare `Get-FileHash .\LumenRaw.ipa -Algorithm SHA256` with the hash in the packaging log.
4. Use Sideloadly or SideStore to sign and install the IPA. Allow the signer to adjust the bundle ID if needed. Logging keeps the fixed subsystem `com.lumenraw.app` even after re-signing. The workflow requires no Apple credentials, signing certificate or provisioning profile.

The project treats Swift and Clang warnings as errors. Generated projects and derived data are disposable. Add new Swift files under the module folders and rerun XcodeGen through the workflow.

The app has no third-party runtime dependencies. Standard hosted runners are free for public repos. For a private repo, keep macOS runs and artifact storage within your [included GitHub Actions usage](https://docs.github.com/en/billing/concepts/product-billing/github-actions) to avoid charges.

## USB and first measurement

Connect the unlocked and trusted phone over USB. Start logging before opening the app.

```powershell
pymobiledevice3 syslog live --subsystem com.lumenraw.app --label
```

Look for `=== LUMENRAW | PHASE 0 | HARDWARE PROBE | STARTUP ===`. The logger category is `HardwareProbe`. To watch for new process crashes in a second shell, use `pymobiledevice3 crash watch LumenRaw`.

1. Put the phone on a stable surface where it cannot rock. Tap **Run hardware probe** and allow the camera prompt. Keep the app in the foreground, leave the USB cable slack and avoid touching the table.
2. There is a two-second settle interval and a 750 ms sensor warm-up before three seconds of measurements. The rear lenses are checked one at a time after motion sampling. The system camera indicator may appear. No photos are captured. The app never requests Photos or location access during this phase.
3. Wait for the HEIC checks to finish. A large encode can take a few seconds. **Stop probe** and backgrounding cancel the run at a safe boundary. A synchronous system encode already in progress may finish before cancellation takes effect.
4. **Copy JSON Report** copies the complete UTF-8 JSON. **Share JSON** passes the same bytes as `LumenRaw-Report.json` to the iOS share sheet. Results are held in memory. Export before quitting. A cancelled repeat leaves the previous result available.
5. Repeat at least twice on a still surface before choosing stability thresholds. A complete sample describes timing and coverage only. It cannot prove the table was still. Compare the peaks and p95 values across runs.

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

## Module boundaries

| Folder | Responsibility |
| --- | --- |
| `App/` | SwiftUI entry point, usage strings, icon and startup banner |
| `Camera/` | Short-lived physical rear photo sessions and format inventory |
| `Diagnostics/` | Main-actor run state, serialized worker, system snapshot, measurements and report |
| `Metal/` | Metal feature queries and bounded resource probes |
| `Motion/` | Timed device-motion sampling and cleanup |
| `Export/` | Destination probes, HEIC tests and primary-item inspection |
| `Processing/` | Reserved for future linear, tiled image processing |
| `UI/` | Probe controls, compact results and sharing |
| `Tests/` | Deterministic Swift host checks outside the app target |

Future modes, including 48, 100 and 200 MP, must keep HEIC, JPEG, 16-bit lossless TIFF and Linear DNG selectable independently of capture mode. File-size estimates may be shown inline. Never add blocking size warnings. Phase 0 implements diagnostics only.
