# HEIC Live Photo Tools for Lightroom Classic (macOS)

Recover the best moment from hundreds of iPhone Live Photos without importing tens
of thousands of intermediate frames. Everything runs locally: no cloud services,
no external AI, nothing uploaded.

![Live Key Photos selector, assisted review](docs/images/selector-assisted.png)

## Features

| Library ▸ Plug-in Extras | What it does |
|---|---|
| **Select Live Photo Key Frames…** | Opens **Live Key Photos**, a native, keyboard-driven review window: large preview, filmstrip of every frame, 100% zoom, comparison with the original still, and on-device recommendations. Only the frames you choose are written (16-bit TIFF by default), imported and stacked with the original. Supports manual, assisted and automatic batch workflows. |
| Extract Live Photo Frames… | Bulk export of every *n*th frame (v1 workflow). |
| Extract Depth, Mattes and Gain Map… | The HEIC's auxiliary images as aligned 16-bit grayscale TIFFs. |
| Read iPhone HEIC Metadata | Live Photo pairing, HDR headroom, capture type, noise, level and similar values in an *iPhone HEIC* metadata panel. |

## How iPhone Live Photos work (and what that means for quality)

- A Live Photo is a **still** (HEIC/JPEG) plus a **~3 s movie** (MOV), linked by a
  content identifier. Alternative moments exist only in the movie. The plugin
  pairs by name and falls back to the content identifier for renamed files. It
  rejects mismatched pairs, and supports JPEG ("Most Compatible") pairs.
- **Video frames are lower resolution than the still** (typically 1920×1440 or
  less, against 12–48 MP). No extraction method recovers detail that wasn't
  captured. The selector shows the trade-off for every recommendation, and
  choosing the original moment keeps the original still (no duplicate is
  written).
- HEIC is **not raw**, but it carries an HDR gain map, depth and mattes. Recent
  iPhones record **10-bit HLG HDR** video, which the plugin can tone-map to SDR or
  keep as HDR.
- PhotoKit has no public API for Apple's "Make Key Photo". Whether Photos adds
  processing beyond the movie is unknown. See the
  [research report](docs/live-photo-quality-research.md), which includes a harness
  for measuring it on real files.

## The selector

**Workflows**

- **Assisted** (default): the top-ranked frame is preselected for each photo.
  Press Enter to accept, or pick another frame.
- **Manual**: starts on the original key moment; recommendations are still shown.
- **Automatic**: analyses the whole selection and shows a summary of proposals,
  photos that keep the original, and photos flagged for review. Nothing is written
  until you commit.

![Comparison with the original still](docs/images/selector-compare.png)

**Keyboard**

| Key | | Key | |
|---|---|---|---|
| ← → | frame | 1–5 | recommendation *n* |
| ↑ ↓ | Live Photo | B | best recommendation |
| Enter | save and next | R | recommended only / all |
| Space | compare with original | A / M | mark frame (save several) |
| Z | 100% zoom | O | original moment |
| S | skip | Esc | finish |

**Recommendations** (on-device: Vision, Core Image, Accelerate)

- **Coarse pass:** every frame is analysed at low resolution for sharpness,
  clipping, noise, camera shift and change between frames, so brief moments
  aren't sampled away.
- **Face pass:** if faces are present, landmark-based eye openness runs on every
  second frame.
- **Fine pass:** a shortlist of frames is analysed at native resolution with Vision
  face landmarks, face capture quality, and attention and objectness saliency.
- **Scene modes:** Automatic, Portrait, Group, Action, Landscape and Technical.
  Weights are editable and each criterion can be turned off.
- **Diverse candidates:** 3–5 distinct moments, chosen by maximal-marginal-
  relevance over perceptual, temporal and expression similarity.
- **Explanations** come only from measured differences, e.g. "Less blur than the
  original key frame (×31 sharpness)" or "More clipped highlights than the
  original key frame (0.0% → 48.3%)".
- **Confidence** (high / medium / low) is a rule-based tier, separate from the
  score. Scores are relative within each Live Photo, not calibrated probabilities.

![Automatic batch selection summary](docs/images/selector-automatic.png)

**In Lightroom**, each saved frame (`IMG_1234_LIVE_F0042.tif`):

- is imported and stacked with its original;
- keeps GPS, camera, lens and its own capture time (key-photo time ± offset);
- has the still's exposure values recorded as *inherited*, not as measured for
  that frame;
- can copy rating, label and keywords (and optionally develop settings, without
  crop).

Re-selecting a frame never duplicates it. Originals are never modified, and
nothing is ever written inside a package. Closing the selector early is fine:
running the command again on the same photos resumes.

## Install

Requires macOS 13+ for the selector (macOS 12+ for the other commands) and
Lightroom Classic 10+.

```sh
make install     # builds heictool + Live Key Photos (universal) and copies the plugin to
                 # ~/Library/Application Support/Adobe/Lightroom/Modules
```

Restart Lightroom Classic, or add `HEICLive.lrplugin` via File ▸ Plug-in Manager.
Keep each `IMG_xxxx.MOV` next to its `IMG_xxxx.HEIC`: import with Image Capture,
or use *Export Unmodified Original* in Photos. For downloaded builds and
signing / notarisation, see [docs/companion-app.md](docs/companion-app.md).

## Performance

Measured on an Apple M4 (16 GB), with synthetic iPhone-size clips (1920×1440 HEVC,
90 frames). Full data is in [docs/benchmarks](docs/benchmarks).

| Measurement | Result | Target |
|---|---|---|
| Open a Live Photo (metadata, timeline) | ~4 ms | |
| First filmstrip thumbnail | ~55 ms | initial display < 2 s ✓ |
| All 90 thumbnails | ~205 ms | |
| Full-resolution frame, uncached seek (median / p95) | 14–17 ms / 16–23 ms | navigation < 100 ms ✓ |
| Full-resolution frame, cached | 0.06 µs | < 100 ms ✓ |
| Analysis per Live Photo, no faces (SDR / 10-bit HLG) | 611 / 533 ms | |
| Analysis with face pass forced on (upper-bound estimate) | 691 ms | |
| Write one 16-bit TIFF frame | 90–125 ms | |
| **500 Live Photos, automatic selection, cold cache** | **297 s (≈101 photos/min)**, peak 176 MB | |
| 500 Live Photos, cached analysis | 99 s, peak 70 MB | |
| Analysis cache for 500 photos | 67 MB | |

The batch run is headless and sequential; the interactive app analyses two photos
concurrently and prefetches ahead of you. Resident memory grows ~22 KB per photo:
that's the small per-photo result kept for the summary, not pixels. An earlier
build without autorelease draining grew to 371 MB at 500 photos; the fix and both
runs are recorded in `docs/benchmarks/`. Clips are synthetic (no faces), so the
face path is an estimate.

## Testing

```sh
make test            # fixtures + heictool (Python/FFmpeg) + selector protocol + Lua plugin (mock SDK)
make bench           # performance (writes docs/benchmarks/*.json)
make quality-report  # pipeline comparison on synthetic fixtures
make snapshots       # README screenshots from the real UI
```

- **Fixtures** are generated, not real photos: rotations, variable frame rate,
  10-bit HLG, full and video range, BT.709 and P3, a blur/clipping analysis scene,
  corrupted files and a `.pvt` package.
- **FFmpeg** is the independent decoder for pixel, orientation and frame-identity
  checks.
- **Lua tests** run the real menu scripts against a mock Lightroom SDK that
  enforces write-access and `addPhoto` rules. The selector menu launches the
  **real app binary** headless.

**What hasn't been tested:**

- Inside Lightroom Classic itself. It isn't installed in the development
  environment, so every Lightroom test is mock-SDK based. A manual smoke test in
  Lightroom is still required.
- On real iPhone Live Photos, and therefore on real faces. See
  [docs/evaluation.md](docs/evaluation.md) for the evaluation harness and the
  outstanding validation work.

## Documentation

- [Research: Apple's Key Photo rendering and extraction quality](docs/live-photo-quality-research.md)
- [Technical summary](docs/technical-summary.md)
- [Selector protocol](docs/selector-protocol.md) · [Companion app](docs/companion-app.md) · [Evaluation](docs/evaluation.md)

## Layout

```
HEICLive.lrplugin/            Lightroom plugin (Lua 5.1)
  Menu*.lua, Runner.lua       menus → Actions
  Actions.lua                 operations incl. selector import (UI-free, tested)
  KeyFrameSession.lua         selector protocol (session / events / resume)
  bin/heictool                CLI helper
  bin/LiveKeySelector.app     companion app
tools/core/                   shared Swift engine: decoding, rendering, analysis, scoring, cache, comparison
tools/heictool/               CLI
tools/selector/               SwiftUI app
tools/bench/, tools/eval/     benchmarks, quality report, evaluation harness
tests/                        fixtures, Python, selector protocol and Lua tests
```

## License

MIT; see [LICENSE](LICENSE).
