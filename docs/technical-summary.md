# Technical summary (v2)

## Architecture

```
Lightroom Classic (Lua 5.1)                      macOS native (Swift, shared tools/core)
┌───────────────────────────────┐   session.json  ┌──────────────────────────────────┐
│ MenuSelectKeyFrames → Runner  │ ──────────────▶ │ LiveKeySelector.app (SwiftUI)    │
│ Actions.selectKeyFrames       │                 │  Engine: prefetch, LRU, cache,   │
│ KeyFrameSession (poll/resume) │ ◀────────────── │  extraction queue, events        │
│ import + stack + metadata     │   events.jsonl  │  Headless script mode (tests)    │
│ (one write txn per batch)     │                 └──────────────┬───────────────────┘
│ v1 menus → heictool (JSON)    │ ──── CLI ─────▶ heictool        │
└───────────────────────────────┘                        tools/core: LiveVideo · Render ·
                                                          Extract · Analysis · Scoring ·
                                                          Cache · Compare · Metrics
```

**Decisions and their reasons:**

- **Native companion app.** `LrView` has no key events, no zoomable image view and
  no fast filmstrip.
  - SwiftUI/AppKit with no dependencies gives arrow-key scrubbing over in-memory
    thumbnails, 100% zoom, and background analysis that doesn't block Lightroom.
  - Electron and local web servers were rejected: heavy, and an unnecessary
    attack surface.
- **File protocol, not sockets.**
  - An append-only `events.jsonl` is crash-safe and resumable.
  - It's trivially testable, so the app's headless mode drives the same engine in
    CI.
  - It keeps Lightroom's catalog writes in Lightroom, inside
    `withWriteAccessDo`, one transaction per poll batch.
- **One shared Swift core.**
  - heictool (CLI, v1 commands unchanged) and the app compile the same sources.
  - The 649-line v1 file was split into modules. Its pairing, metadata and
    layer code moved over unchanged; only frame decoding was replaced.
- **AVAssetReader over AVAssetImageGenerator.**
  - Exact timestamps, including variable frame rate.
  - Native 10-bit YCbCr buffers.
  - HDR control before macOS 15.
  - Sequential passes for thumbnails and analysis.
  - Numbers are in §Measurements.
- **Coarse-to-fine analysis.**
  - Every frame gets cheap metrics at ≤384 px, so nothing is sampled away.
  - Faces are probed on 5 frames; the face/eye pass runs on every second frame
    only when faces exist.
  - Vision and saliency run at native resolution on a shortlist (~13–18 frames).
  - Metrics are cached by fingerprint + algorithm version; scoring settings don't
    invalidate them, so re-scoring is instant.
- **Selection ≠ enhancement.**
  - No sharpening, denoising or super-resolution exists in the pipeline.
  - Ranking runs on faithful decoded frames.
  - Every recommendation states the resolution trade-off against the still.

## Image-quality changes v1 → v2 (measured on synthetic fixtures)

| Area | v1 | v2 | Evidence |
|---|---|---|---|
| Decode | 8-bit BGRA (half-float only for tiff16) | Native 4:2:0 YCbCr at source depth → CI half-float | `LiveVideo.pixelFormat` |
| HDR (10-bit HLG) SDR output | Highlights clipped by the decoder's BGRA conversion | Tone-mapped (`kCIImageToneMapHDRtoSDR`) | `hdr.MOV` SDR: peak 1.0, ramp keeps 648 levels |
| HDR output | none | HEIC 10-bit HLG / TIFF16 HLG / TIFF32 linear; peak 4.93× SDR white | `HDRTests` |
| Colour space | always Display P3 | sRGB for BT.709, Display P3 for P3/2020 | `ColourTests` |
| Frame timing | assumed constant interval for the key frame | real PTS timeline, nearest-frame key, frame-exact seeks | `vfr.MOV` 40/40 |
| Bit depth (10-bit ramp) | 8-bit JPEG: 380 levels | 16-bit TIFF: 648 levels | `HDRTests.test_8bit_output_bands` |
| TIFF validity | copied the HEIC's tile tags → malformed tiled TIFF (FFmpeg decoded it as black) | descriptive tags only; strip LZW | `FileValidityTests` |
| Exposure EXIF | copied from still as if measured | stripped by default, recorded as "inherited, not measured" | `MetadataTests` |
| Original key moment | re-encoded duplicate | original still kept, no file written | selector tests |

Honest caveats:

- **16-bit SDR output is not an improvement for 8-bit sources.** v1's half-float
  tiff16 path already kept similar precision (646 vs 648 levels on the 10-bit
  ramp). For 8-bit iPhone SDR video, v2's gains are correct colour tagging,
  timing, metadata and file validity, **not detail**.
- **None of this is compared with Apple's rendering yet.** That needs real
  exports; see the [research report](live-photo-quality-research.md).

## Measurements

Apple M4, 16 GB; synthetic iPhone-size clips (raw JSON in `docs/benchmarks/`).

| | Result |
|---|---|
| First thumbnail / all 90 thumbnails | 55 ms / 205 ms |
| Full-res seek, median / p95 | 14–17 / 16–23 ms (cached: 0.06 µs) |
| Analysis per Live Photo | 533–611 ms (691 ms with the face pass forced) |
| TIFF16 frame write | 90–125 ms |
| 500 Live Photos, automatic, cold | 297 s (101 photos/min), peak RSS 176 MB |
| 500 Live Photos, cached | 99 s, peak RSS 70 MB |
| Memory before / after the autorelease + eviction fix (500 photos) | 371 MB → 176 MB peak |
| Synthetic evaluation (`eval-synthetic.json`) | top-1 / top-3 accepted, sharpness Kendall τ 0.8, 5 diverse candidates over 1.57 s. **Synthetic labels; not a real-world accuracy figure.** |

## Testing

| Suite | Count | What it exercises |
|---|---|---|
| `tests/tool` (Python + FFmpeg) | 63 | v1 contract, exact frames, rotation vs FFmpeg, range, colour, HDR, metadata, duplicates, Unicode paths, originals untouched, corrupt files, packages, analysis/recommendations/cache, comparison metrics, decoder validity |
| `tests/selector` (app binary, headless) | 12 | protocol structure, events/state, original/skip/key-frame dedupe, resume, errors, destination/format, automatic decisions, package safety, protocol version, bounded memory |
| `tests/lua` (mock Lightroom SDK) | 56 | JSON, MakerNote/fields, heictool wrapper, plugin structure, v1 menus end-to-end, selector session/poll/crash/attach, selector menu end-to-end with the real app |

**Not tested:**

- Lightroom Classic itself (not installed here).
- Real iPhone Live Photos.
- Real faces (synthetic fixtures contain none).
- Dolby Vision RPU behaviour.
- Intel Macs: binaries are built universal, but run only on Apple Silicon here.
