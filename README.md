# HEIC Live Photo Tools — Lightroom Classic plugin (macOS)

Gets at the parts of iPhone captures that Lightroom ignores on import:

| Menu (Library ▸ Plug-in Extras) | What it does |
|---|---|
| **Extract Live Photo Frames…** | Decodes every frame of the Live Photo video and adds them as stills (JPEG / HEIC / 8- or 16-bit TIFF), stacked under the original. Each frame keeps the camera EXIF + GPS and gets its own capture time (key-photo time ± offset), so they sort correctly. The key photo is always included. Also unpacks multi-image HEIC (bursts and sequences). |
| **Extract Depth, Mattes and Gain Map…** | Saves the HEIC's auxiliary images (depth/disparity, portrait matte, skin/hair/teeth/glasses/sky mattes, HDR gain map) as 16-bit grayscale TIFFs. They're upright and scaled to the photo so they line up as layers. |
| **Read iPhone HEIC Metadata** | Fills an **iPhone HEIC** metadata tagset: Live Photo pairing, duration, frame count, key-photo time, HDR headroom/gain, gain-map type, capture type, scene color temperature, signal/noise, noise amplitude, how far off level the phone was, focus distance, and which aux layers exist. |

## How iPhone files are actually stored

* **Live Photo frames are not inside the HEIC.** The iPhone writes a pair, `IMG_1234.HEIC` (one still) and `IMG_1234.MOV` (~3 s of video). They're linked by an Apple *ContentIdentifier*. The plugin finds the video by base name. If you've renamed the files, it scans the folder for a video with the same ContentIdentifier, and it rejects same-name videos whose identifier differs. **The .MOV must be on disk next to the photo.** To keep both files, use Image Capture, or Photos ▸ File ▸ Export ▸ *Export Unmodified Original*. A plain drag-out or "Export as JPEG" drops the video.
* **HEIC isn't raw.** It's already processed (8-bit, or 10-bit for HDR), so there's no extra raw latitude to recover. What it does carry is side data. The HDR gain map shows where highlights went above SDR white. Depth and the semantic mattes are Apple's own segmentation. The MakerNote values help with denoise, white balance and straightening decisions. For real raw latitude, shoot ProRAW (DNG).

## Limitations

* **macOS only.** The helper uses AVFoundation / ImageIO.
* The Lightroom SDK can't add file formats, hook into import, or feed external masks into Develop. So: run the menus after import, and use the extracted layers in Photoshop or other tools.
* Live Photo video is lower resolution than the still (typically 1920×1440 or less), so extracted frames are too.
* Frames inherit the still's EXIF (exposure values included), which won't exactly match each video frame.
* Apple doesn't document MakerNote tags. Names follow ExifTool's reverse-engineering and are best-effort. "Off Level By" is a magnitude only (no direction).
* HDR (HLG / Dolby Vision) video is rendered to Display P3. Choose TIFF 16-bit to keep the most precision.

## Build, install, test

Requires Xcode command-line tools. Tests also need `luajit` and `ffmpeg` (`brew install luajit ffmpeg`).

```sh
make build     # universal (arm64 + x86_64) HEICLive.lrplugin/bin/heictool
make test      # builds synthetic fixtures, runs tool + Lua suites
make install   # copies the plugin into ~/Library/Application Support/Adobe/Lightroom/Modules
```

Then restart Lightroom Classic, or add the folder via File ▸ Plug-in Manager ▸ Add.

### What the tests cover

* `tests/fixtures/make_fixtures.swift` synthesizes iPhone-like files with no real photos needed. They cover a Live Photo pair (MakerNote, ContentIdentifier, still-image-time track, 90°-rotated video, frame number encoded in the pixels), disparity, mattes and gain map, a renamed pair, a mismatched pair, a "Most Compatible" JPEG + MOV, a plain HEIC and a 3-image burst.
* `tests/tool/` (Python) checks heictool output against independent decodes by ffmpeg. That covers the correct frames, rotation, key-photo selection, shifted capture times, formats/bit depth, layer values and pairing rules.
* `tests/lua/` checks the JSON decoder, MakerNote and field mapping, and command quoting. It also runs **the real menu scripts end-to-end against a mock Lightroom SDK** with the real binary, in a folder named `Bob's iPhone trip`. The mock enforces SDK rules: catalog writes only inside `withWriteAccessDo`, no duplicate `addPhoto`, only declared string fields.

The mock follows the SDK documentation; it isn't Lightroom. Do a smoke test in Lightroom Classic itself before relying on the plugin.

## Layout

```
HEICLive.lrplugin/        the plugin (Lua 5.1)
  Info.lua                menus, metadata provider
  Menu*.lua               dialogs → Runner → Actions
  Actions.lua             the three operations (UI-free, tested)
  Fields.lua, AppleMakerNote.lua, HeicTool.lua, JSON.lua, Util.lua
  MetadataDefinition.lua, MetadataTagset.lua
  bin/heictool            built native helper
tools/heictool/heictool.swift   helper source: info | movinfo | frames | images | layers
tests/                    fixtures generator, Python tool tests, Lua tests + SDK mock
```
