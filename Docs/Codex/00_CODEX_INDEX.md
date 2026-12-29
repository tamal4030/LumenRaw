# LumenRaw — Codex Implementation Index (`iPhone15,5` / iOS 27.3)

Copy `ChatGPT/` into the `LumenRaw` Xcode/Swift 6 repo. **Read only the files for your active phase.**

## Hard Rules
- **Target:** iPhone 15 Plus (`iPhone15,5`), A16 Bionic (`G15P`/`Apple8`), 6 GB RAM, **iOS 27.3**.
- **Build:** Swift 6 strict concurrency, `SWIFT_TREAT_WARNINGS_AS_ERRORS: YES`, `GCC_TREAT_WARNINGS_AS_ERRORS: YES`, **Codemagic CI only** (do not push blindly to `main`).
- **RAM:** Jetsam `~2.96 GiB` (`3,180 MB`, no IML entitlement) → **cap `≤ 1,500 MB` (`1,430.5 MiB`)**; 200 MP peak **`1,044.0 MiB` (`1,094.7 MB`)**.
- **GPU (`Apple8`):** `supports32BitFloatFiltering == false` → **NO `.sample()` on `float32`**; use `.read()` + manual interpolation (`rgba16Float`/`r16Float`/`bgr10a2Unorm` for display). `readWriteTextureTier == 2`, `16,384 px` edge, `32 KB` tg pool.
- **Philosophy & Modes:** Pure physics/math/Metal (**zero CoreML/AI**, zero oversharpening). 4 modes: `PRO` · `LONG EXP` · `HDR` · `ULTRA HD` (`48/100/200 MP`).

## Phase → Files to Read

| Task | Read ONLY | Skip |
|---|---|---|
| **Shared ABI** | `SharedABI/LumenRawABI.h`, `01_CORE_CONTRACTS.md` | `02–04` |
| **Phase 2 (`PRO` + `LONG EXP`)** | `01_CORE_CONTRACTS.md`, `02_PHASE2_LONG_EXP.md`, `SharedABI/LumenRawABI.h`, `Verification/TestVectors.json` (`phase2`) | `03`, `04` |
| **Phase 3 (`HDR` + Combiner + DNG 1.4)** | `01_CORE_CONTRACTS.md`, `03_PHASE3_HDR_ENGINE.md`, `SharedABI/LumenRawABI.h`, `Verification/TestVectors.json` (`phase3`) | `02`, `04` |
| **Phase 4 (`ULTRA HD` + HEIF `grid`)** | `01_CORE_CONTRACTS.md`, `04_PHASE4_ULTRA_HD.md`, `SharedABI/LumenRawABI.h`, `Verification/TestVectors.json` (`phase4`) | `02` |
| **Host Unit Tests** | `Verification/TestVectors.json` (`python Verification/generate_vectors.py`) | `Docs/` |

## File Map
- `01_CORE_CONTRACTS.md` — Hardware, RAM/`MTLHeap`, color graph, MSL helpers, Swift 6 actors/thermal.
- `02_PHASE2_LONG_EXP.md` — `PRO` Natural/Flat, `xf20`/`x420` + `1.0 s` RAW Bulb, gyro/RS, Modes A/B/C, `LRAWCHK1`, Day-1 probes.
- `03_PHASE3_HDR_ENGINE.md` — Chained `≤8` brackets, `.lrawstack`, metering, BLUE + 2D FFT Wiener, `OpcodeList2`/MLRI/HR, NR/RL/TM/AgX, Gain Map, DNG 1.4.
- `04_PHASE4_ULTRA_HD.md` — Wronski MFSR, `2×108 MiB` tiled OOC, `VT` Main10 HEIF `grid`, tremor/`CoreHaptics`.
- `SharedABI/LumenRawABI.h` — C/Swift/MSL bridging header (`static_assert` locked, zero `float3`).
- `Verification/TestVectors.json` + `generate_vectors.py` — Golden vectors (`1e-4` rel / `1e-5` abs / exact binary).
