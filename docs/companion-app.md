# LiveKeySelector companion app

## Why a native app

The Lightroom Classic SDK's `LrView` dialogs can show static pictures, but they
can't:

- receive key events, so no arrow, Enter or number shortcuts;
- zoom or scroll an image at 100%;
- update a filmstrip of 45–90 thumbnails at interactive rates.

They also block Lightroom while modal. The selector therefore runs as a small
SwiftUI/AppKit app, about 1,200 lines on top of the shared `tools/core` engine,
which heictool also uses. It has no Electron, no web server and no third-party
dependencies.

## Build

`make build` compiles `tools/core/*.swift` + `tools/selector/*.swift` for arm64 and
x86_64 (macOS 13+). It creates `HEICLive.lrplugin/bin/LiveKeySelector.app`,
ad-hoc signs it (`codesign --sign -`) and bundles it inside the plugin.

## Installation and Gatekeeper

- **Built locally** (`make install`): files you build yourself aren't quarantined,
  so the ad-hoc signed app runs.
- **Downloaded zip**: macOS quarantines downloaded files, and Gatekeeper blocks
  ad-hoc signed apps from the internet. The plugin runs `xattr -dr
  com.apple.quarantine` on its own `bin/` folder before launching. If macOS still
  refuses, right-click the app → Open once, or run
  `xattr -dr com.apple.quarantine HEICLive.lrplugin`.
- **Proper distribution** needs a Developer ID certificate and notarisation:

  ```sh
  codesign --force --options runtime --timestamp --sign "Developer ID Application: NAME (TEAMID)" \
      HEICLive.lrplugin/bin/LiveKeySelector.app HEICLive.lrplugin/bin/heictool
  ditto -c -k --keepParent HEICLive.lrplugin HEICLive.zip
  xcrun notarytool submit HEICLive.zip --keychain-profile PROFILE --wait
  xcrun stapler staple HEICLive.lrplugin/bin/LiveKeySelector.app
  ```

  No entitlements are needed: the app reads files the user selected in Lightroom
  and writes beside them. It isn't sandboxed, because App Sandbox would block
  writing next to arbitrary originals without a user-granted folder.

## Runtime design

| Concern | Implementation |
|---|---|
| First display | Opening a clip is a metadata read (~4 ms). Thumbnails stream in from the coarse pass (first one ~55 ms at 1920×1440), and the still preview is shown straight away. |
| Frame navigation | Thumbnails are in memory, and the full-resolution frame is decoded after 80 ms of rest (seek ~12–18 ms median). Full frames sit in an 8-frame LRU. |
| Prefetch | The next 3 photos and the previous one are loaded and analysed in the background (`OperationQueue`, max 2 concurrent). |
| Memory | Photos more than 3 away from the current one drop thumbnails and decoders but keep their analysis. Headless mode drops pixels after each photo. |
| Cache | Analysis metrics live on disk, keyed by source fingerprint and algorithm version, with LRU eviction at 512 MB. Changing scoring settings only re-scores, with no decoding. |
| Extraction | Runs on a background serial queue, so pressing Enter advances immediately. Files are written atomically (temp file + rename). |
| Crash safety | Each decision is appended to `events.jsonl` and `state.json` as it happens. |

## Keyboard

| Key | Action |
|---|---|
| ← → | previous / next frame (within the filtered set when "Recommended only" is on) |
| ↑ ↓ | previous / next Live Photo |
| Enter | save the selected (and marked) frames, then advance |
| Space | compare with the original still |
| Z | 100% zoom |
| S | skip |
| 1–5 | jump to recommendation *n* |
| B | jump to the best recommendation |
| R | recommended frames only / all frames |
| A or M | mark a frame, to save several from one Live Photo |
| O | go to the original key moment; Enter then keeps the original, writing no file |
| I | score overlay |
| ? | help |
| Esc | finish and return to Lightroom |

## Snapshot mode (documentation screenshots)

```sh
LiveKeySelector --session session.json --snapshot out.png [--frame N] [--compare] [--scores] [--summary]
```

This renders the window off-screen once analysis is ready, then exits. The README
screenshots were produced this way from the synthetic fixtures.
