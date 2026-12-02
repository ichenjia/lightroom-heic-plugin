# Live Photo alternative-frame quality: research report

*Status: December 2026. Facts are tagged by evidence level:*

- **[Verified-SDK]**: read from the macOS SDK headers on the build machine.
- **[Verified-Exp]**: measured on this machine with the tools in this repository.
  Numbers below come from `make bench` / `make quality-report`.
- **[Reported]**: third-party reports; not independently confirmed.
- **[Hypothesis]**: unconfirmed. Each comes with the experiment that would settle
  it, and those experiments need real iPhone data that this repository doesn't
  have.

No real iPhone Live Photos or Apple Photos exports were available while this was
written. **No claim below about Apple's Key Photo rendering is based on
measurement.** The harness to measure it is in place; see
[Running the comparison on real data](#running-the-comparison-on-real-data).

## 1. Summary

1. A Live Photo is a still (HEIC or JPEG) plus a short movie (MOV, typically HEVC,
   about 1.5 s either side of the still), linked by an Apple content identifier.
   The alternative frames exist **only in the movie**.
2. Video frames are lower resolution than the still: about 1440×1080 to 1920×1440
   against 12–48 MP stills **[Reported]**. Apple's own PhotoKit API models video
   frames as rendered at a fraction of the still's size **[Verified-SDK]**. No
   extraction method can recover the still's native detail from a video frame.
3. PhotoKit has **no public API** for setting an alternative key photo:
   `PHLivePhotoEditingContext.photoTime` is read-only **[Verified-SDK]**.
4. Whether Photos' "Make Key Photo" uses information beyond the movie (for example
   fusing static detail from the still), sharpens, denoises or upscales is
   **unknown** **[Hypothesis H1–H6]**. Reports describe the result as lower
   resolution and less clear than the original still **[Reported]**.
5. For faithful extraction, the best pipeline on macOS is AVAssetReader with native
   YCbCr output (8- or 10-bit) and colour conversion in Core Image floating
   point. That means range and matrix handled correctly, the source's colour space
   kept, and HDR either tone-mapped (SDR output) or preserved (HDR output)
   **[Verified-Exp]**. AVAssetImageGenerator with zero tolerance turned out to be
   equally frame-exact and fast; see §6 for why the reader is still used.
6. AirDropped Live Photos arrive as an undocumented `.pvt` package containing
   still + movie + `metadata.plist` **[Reported]**. These can be read safely
   (read-only); the plugin never writes inside packages. I found no public
   evidence of a `.photosasset` format.

## 2. What a Live Photo contains

| Component | Evidence | Notes |
|---|---|---|
| Still `IMG_xxxx.HEIC` / `.JPG` | [Verified-Exp] fixtures; widely documented | One primary image. `heictool info` reports `imageCount`; a Live Photo still is expected to be 1 **[Hypothesis — check with real files]**. |
| Pairing | [Verified-Exp] | MakerNote tag 0x0011 (`ContentIdentifier`) in the still equals `com.apple.quicktime.content.identifier` in the movie. ImageIO pads the MakerNote string to 36 characters (UUID length). |
| Movie `IMG_xxxx.MOV` | [Verified-Exp] | Video track + `mdta/com.apple.quicktime.still-image-time` timed metadata marking the key-photo time. `heictool timeline` lists every timed-metadata identifier, so other Apple tracks (e.g. `live-photo-info`) can be inspected on real files. |
| Auxiliary images in the HEIC | [Verified-SDK] | Depth/disparity, portrait matte, semantic mattes (skin, hair, teeth, glasses, sky), Apple HDR gain map, ISO 21496-1 gain map (macOS 15+ API). All belong to the **still**; none exist per video frame. |
| Apple MakerNote | [Reported: ExifTool Apple.pm] | HDR headroom/gain, scene colour temperature, signal-to-noise, acceleration vector, etc. Undocumented by Apple. |

Does the HEIC hold alternative frames? No evidence suggests it does. A HEIF file
*can* hold several images, and the plugin handles those (bursts and sequences via
`heictool images`), but a Live Photo's motion is the paired movie.
**[Hypothesis H0]**: `heictool info IMG.HEIC` on real Live Photos reports
`imageCount: 1`.

## 3. PhotoKit [Verified-SDK]

From `Photos.framework/Headers` (macOS SDK on the build machine):

- `PHLivePhotoEditingContext`:
  - `photoTime` is **readonly** ("The time of the still image within the live
    photo").
  - Editable properties are only `frameProcessor` and `audioVolume`.
  - There's no API for choosing a new key photo; Apple reserves that for
    Photos.app.
- `PHLivePhotoFrame`:
  - `type` is `PHLivePhotoFrameTypePhoto` (the still) or
    `PHLivePhotoFrameTypeVideo`.
  - `renderScale` is "the scale of the frame relative to the full-size image". In
    Apple's own editing pipeline, video frames are a different, smaller-scale
    source than the still.
- `PHAssetResourceType` includes `PairedVideo`, `FullSizePairedVideo` (edited
  video), `AdjustmentData`, `FullSizePhoto` (edited render),
  `AdjustmentBasePairedVideo` and `PhotoProxy` (macOS 14+).
  - A key-photo change in Photos is stored as an edit: adjustment data plus a
    rendered full-size photo **[Hypothesis — inspect `AdjustmentData` of an asset
    with a changed key photo]**.

Implication: a third-party tool can only reproduce Apple's behaviour by rendering
frames itself. It can't ask PhotoKit for "the key photo at time *t*".

## 4. Apple's alternative Key Photo rendering: open questions

| # | Hypothesis | Experiment (tools in this repo) | Deciding observation |
|---|---|---|---|
| H1 | B's pixel dimensions equal the original still's (upscaled) rather than the video's | `quality_report.py --still A --apple B` → Pixels column | B = A's size → upscaled; B = video size → native |
| H2 | B has no more resolved detail than the video frame | Spectrum `highFrequencyFraction`: B at native size vs B downscaled to video size vs D | If B's energy above the video's Nyquist is ≈ 0, the extra pixels are interpolated |
| H3 | Photos sharpens and/or denoises the frame | Aligned B vs D: mid/high band energy, noise σ, PSNR/SSIM | B > D in mid-high bands with halos → sharpening; lower σ → denoising |
| H4 | Photos uses information beyond the movie (e.g. static detail or colour from the still) | ΔE(B, A) vs ΔE(B, D); detail in static regions of B vs D at the same scale | B closer to A than the movie allows → fusion with the still |
| H5 | HDR handling: B keeps or drops an HDR gain map | `heictool info B` (aux list), `measure` headroom | Gain map / headroom present or absent; matches the [Reported] note that HDR data is purged |
| H6 | B is cropped or stabilised differently from the raw movie | Alignment transform in `compare` (homography vs translation, scale) | Non-unit scale or rotation → crop or stabilisation |

**What the plugin does about it:** it treats Apple's rendering as unknown. It
offers the **faithful** frame with no enhancement and says so explicitly in the
UI. A video frame is never presented as equivalent to the still, and the
resolution trade-off is shown for every recommendation.

## 5. Colour, HDR, range and bit depth [Verified-Exp unless noted]

| Aspect | iPhone source | What the v2 pipeline does | Evidence |
|---|---|---|---|
| SDR video | 8-bit HEVC, BT.709 primaries/transfer/matrix, video range **[Reported]** | Native 4:2:0 YCbCr decode; CI converts in half-float; output tagged **sRGB** (same primaries as BT.709) | `red709.MOV` → sRGB profile, encoded values preserved |
| Wide-gamut SDR | P3-tagged streams | Output **Display P3** | `redP3.MOV` → Display P3 profile |
| Video vs full range | iPhone uses video range (16–235) **[Reported]** | Range from the format description, handled by CI | `levels.MOV`: black < 2%, white > 98% of 16-bit range |
| HDR video | 10-bit HEVC, BT.2020, HLG, with Dolby Vision metadata on recent iPhones **[Reported]** | **SDR mode:** `kCIImageToneMapHDRtoSDR` (macOS 11+) → Display P3, 16-bit TIFF. **HDR mode:** HEIC 10-bit or TIFF 16-bit in BT.2100 HLG (PQ for PQ sources), or 32-bit float linear Display P3 | `hdr.MOV`: SDR peak = 1.0; HDR outputs peak 4.93× SDR white (= 1000 / 203 nit HLG reference), 37.5% of pixels above SDR white |
| Dolby Vision RPU | Present on recent iPhones **[Reported]** | Not used; the HLG-compatible base layer is decoded | Untested on real DV files |
| Bit depth | 10-bit HDR | 10-bit values flow into 16/32-bit outputs | 10-bit ramp: 648 distinct 16-bit levels (tiff16) vs 380 (8-bit JPEG) |
| Orientation | Rotation via track transform | Mapped to EXIF-style orientation incl. mirrored | Matches FFmpeg auto-rotate for 0/90/180/270 and portrait-stored |
| Timing | Variable frame rate possible | Timeline from real presentation timestamps; key frame = nearest to still-image-time | `vfr.MOV`: all 40 frames exact by index |

What 16-bit output does and doesn't do: a 16-bit TIFF of an 8-bit source holds the
**same captured information** as the 8-bit frame. The benefit is avoiding extra
rounding from colour conversion, and leaving headroom for Lightroom edits. It
does not add detail. For 10-bit HDR sources, 16-bit output keeps the extra
precision that 8-bit output discards.

## 6. AVAssetReader vs AVAssetImageGenerator

See [§8](#8-measurements) for numbers (`docs/benchmarks/generator-vs-reader.json`).

| | AVAssetReader (chosen) | AVAssetImageGenerator |
|---|---|---|
| Frame addressing | Exact presentation timestamps from the compressed sample table; seek by timeline index | By time. **Exact only with zero tolerance** (40/40 measured); the default tolerance returned the right frame 2/40 times |
| Latency (1920×1440) | 16 ms median | 16 ms median (equal) |
| Output | Native CVPixelBuffer (8/10-bit YCbCr, IOSurface) → CI float | CGImage. SDR 8-bit by default; HDR needs `dynamicRangePolicy = .matchSource` (**macOS 15+ only**) |
| Sequential access | One decode pass for thumbnails and analysis of every frame | One request per frame |
| HDR / colour control | Full (tone map or preserve, choose output space) | Limited before macOS 15 |

Decision: AVAssetReader for everything, combining a sequential pass for
thumbnails and analysis with a `timeRange` seek for single frames. The deciding
factors are sequential access, native 10-bit buffers and pre-macOS-15 HDR
control. Frame accuracy and speed don't separate the two, provided the generator
uses zero tolerance **[Verified-Exp]**.

## 7. AirDrop packages

- AirDropped Live Photos are delivered as a `.pvt` package (private
  `com.apple.private.live-photo-bundle` type) containing the still, the movie and
  a `metadata.plist` **[Reported]**. The `IMG_9001.pvt` fixture mirrors that
  layout.
- `heictool package <dir>` inspects a package **read-only**: files, plist keys and
  Live Photo pairs.
- **Safety:** if an original lives inside a package (`.pvt`, `.photosasset`,
  `.photoslibrary` …), outputs are written **beside the outermost package, never
  inside it**. This is tested.
- `.photosasset`: no public documentation or sample was found. If such packages
  exist, `heictool package` will list their contents so support can be assessed
  on real data.
- Lightroom's importer is not expected to look inside package bundles
  **[Hypothesis — untested in Lightroom]**. Users may need to reveal the package
  contents (Show Package Contents) or copy the pair out before importing.

## 8. Measurements

All measured on an Apple M4 (16 GB), macOS 27.0.1. Raw data is in
`docs/benchmarks/`. **Every clip is synthetic** (see `tests/fixtures`); nothing
here involves Apple's rendering.

**AVAssetReader vs AVAssetImageGenerator** (`generator-vs-reader.json`):

| | Reader seek (ours) | Generator, zero tolerance | Generator, default tolerance |
|---|---|---|---|
| Correct frame, variable-frame-rate clip (40 frames) | 40 / 40 | 40 / 40 | **2 / 40** |
| Latency at 1920×1440, median / p95 | 16.3 / 20.4 ms | 16.2 / 20.1 ms | – |
| 10-bit HLG output | native 10-bit `x420` buffer | 16-bit, no colour-space name; 16-bit BT.2100 HLG with `.matchSource` (macOS 15+) | – |

This corrects an assumption I had going in: **configured with zero tolerance,
AVAssetImageGenerator is just as frame-exact and fast.** Default tolerance is not
frame-exact. AVAssetReader remains the choice because:

- one sequential pass produces thumbnails and analysis for every frame;
- it hands over native YCbCr buffers for Core Image to convert;
- HDR control works on macOS 12–14, where `dynamicRangePolicy` doesn't exist.

**v1 vs v2 vs FFmpeg** (`quality-synthetic.md`):

- **10-bit HLG ramp, SDR output:** v1 8-bit JPEG has 380 distinct luma levels;
  v2 16-bit TIFF has 648. v2's HDR outputs keep a peak of 4.93× SDR white, while
  SDR outputs peak at 1.0.
- **v1 vs v2 agreement:** PSNR 49–58 dB, SSIM ≥ 0.998. For 8-bit SDR sources the
  pipelines render essentially the same image. v2's gains there are colour
  tagging (sRGB for BT.709 sources), exact timing, metadata and file validity,
  **not detail**.
- **FFmpeg vs ours:** geometry and frame identity agree. Colour differs (ΔE76 ≈ 5
  on the HEVC SDR scene), because FFmpeg does no colour management. Use it as a
  geometry/frame reference, not a colour reference.
- **"Distinct luma levels"** is only meaningful on smooth gradients. Compression
  artefacts inflate it on textured content (8-bit JPEG: 3,499 vs 135 for 16-bit
  TIFF).
- **Detail vs interpolation:** a Lanczos 3× upscale of a frame keeps less than
  25% of the source's top-band (0.25–0.5 cycles/px) energy share (test
  `test_upscaled_frame_has_no_new_detail`). This is how H2 distinguishes real
  detail from added pixels.

**Performance at iPhone size** (1920×1440 HEVC, 90 frames):

- first thumbnail 55 ms;
- uncached full-resolution seek 14–17 ms median;
- analysis 533–611 ms per Live Photo (no faces), 691 ms with the face pass
  forced on;
- 500 photos in 297 s cold or 99 s from cache, with 176 MB peak memory.

## 9. Running the comparison on real data

1. On the iPhone, open a Live Photo → Edit → Live → choose a new key photo → Make
   Key Photo → Done.
2. On a Mac, export **both**:
   - File → Export → *Export Unmodified Original* (gives `IMG.HEIC` + `IMG.MOV`:
     A and the movie);
   - File → Export → *Export 1 Photo* at full size, or AirDrop with "All Photos
     Data" (gives B, Apple's rendered key photo).
3. Run:

   ```sh
   make build fixtures
   python3 tools/bench/quality_report.py --still IMG.HEIC --apple IMG_apple.heic --out report.md
   ```

   The harness finds the movie frame that best matches B, renders C (v1), D (v2)
   and E (FFmpeg), and reports per-image metrics. It also reports aligned PSNR,
   SSIM and ΔE for B–C, B–D, B–E, A–B, C–D, D–E and A–D.
4. Use the H1–H6 table above to interpret the results. Please contribute anonymised
   numbers (not photos) back to `docs/benchmarks/`.

## 10. Recommended extraction method

1. Pair still and movie by content identifier, rejecting mismatches. Accept JPEG
   stills ("Most Compatible").
2. Build the timeline from real presentation timestamps. The key frame is the one
   nearest the still-image-time.
3. Decode with AVAssetReader in **native YCbCr at source bit depth**. Let Core
   Image convert range, matrix and transfer in floating point.
4. Output **16-bit TIFF** in the source's colour space (sRGB for BT.709, Display P3
   for wider). Tone-map HDR for SDR delivery, or keep HDR in HEIC 10-bit HLG,
   TIFF 16-bit HLG or TIFF 32-bit linear.
5. Carry GPS, camera, lens and capture time (shifted by the frame offset).
   **Strip** exposure tags, which belong to the still, and record them as
   inherited text.
6. Keep the original still when the original moment is chosen; never re-encode it.
7. Keep enhancement (sharpening, denoising, super-resolution) out of extraction.
   The plugin currently offers none, deliberately. If added, it must be opt-in,
   labelled, and never used in the analysis that ranks frames.
