# Plugin ⇄ LiveKeySelector protocol (version 1)

The Lightroom plugin and the native selector app talk through three local files in
a per-selection session folder:

```
~/Library/Application Support/Adobe/Lightroom/HEICLive/sessions/<sessionId>/
    session.json    plugin → app   written once, before launch
    events.jsonl    app → plugin   append-only event log, tailed by the plugin
    state.json      app            resumable decision record (atomic rewrites)
```

There's no server, socket or network access. The `sessionId` is a deterministic
hash of the selected photo paths, so selecting the same photos again resumes the
same session.

## Launch

```sh
open -n -a ".../HEICLive.lrplugin/bin/LiveKeySelector.app" --args --session ".../session.json"
```

Headless mode is for tests and automation:

```sh
LiveKeySelector --session session.json --script script.json
```

## session.json

| Field | Type | Notes |
|---|---|---|
| `protocolVersion` | int | must be `1`; the app exits with status 2 otherwise |
| `sessionId` | string | |
| `photos` | `[{id, path}]` | `id` is opaque to the app (the plugin uses `LrPhoto.localIdentifier`) |
| `workflow` | `manual` \| `assisted` \| `auto` | default `assisted` |
| `output.format` | `tiff16` \| `tiff` \| `heic` \| `jpeg` \| `tiff32` | default `tiff16` |
| `output.quality` | 0–1 | JPEG / HEIC |
| `output.dynamicRange` | `sdr` \| `hdr` | `hdr` only with heic / tiff16 / tiff32 |
| `output.destination` | path or `""` | `""` = next to the original (never inside a package) |
| `output.exposure` | `strip` \| `inherit` | exposure EXIF from the still: removed (default) or kept |
| `scoring.mode` | `auto` \| `portrait` \| `group` \| `action` \| `landscape` \| `technical` | |
| `scoring.weights` | `{criterion: number}` | overrides merged onto the mode's defaults |
| `scoring.disabled` | `[criterion]` | |
| `scoring.minImprovement` | number | automatic workflow threshold |
| `scoring.minConfidence` | `low` \| `medium` \| `high` | automatic workflow threshold |
| `eventsPath`, `statePath` | path | |
| `cacheDir` | path, optional | analysis cache; default `~/Library/Caches/com.softmaxdata.heiclive/analysis` |

Every field except `protocolVersion`, `sessionId`, `photos`, `eventsPath` and
`statePath` may be omitted.

## events.jsonl

The log has one complete JSON object per line, appended with a single write. `seq`
increases monotonically and continues across resumed runs. Readers keep the byte
offset and last `seq` they've processed, and leave a partial last line for the
next poll.

| `type` | Fields | Meaning |
|---|---|---|
| `ready` | `pid`, `protocol`, `photos`, `resumedDecisions` | app started (the plugin uses `pid` for liveness checks) |
| `selected` | `photoId`, `photoPath`, `frames[]`, `stillWidth`, `stillHeight`, `recommendation?` | frames written; import them |
| `keptOriginal` | `photoId`, `photoPath` | the original key photo was chosen; nothing written |
| `skipped` | `photoId`, `photoPath` | |
| `needsReview` | `photoId`, `photoPath`, `reason` | automatic workflow was uncertain |
| `error` | `photoId`, `photoPath`, `message` | e.g. missing or damaged MOV |
| `progress` | `done`, `total`, `timing`, `peakMemoryMB` | headless mode only |
| `finished` | `reason` (`completed` \| `cancelled`), `decisions` | written exactly once when the app quits |

Each entry in `frames[]` has the form `{index, time, offset, isKey, path, format,
width, height, bitsPerComponent, colorSpace, hdr, toneMapped, inheritedExposure,
existing?}`. `existing: true` means the deterministic output file was already
there, so it was reused rather than rewritten.

`recommendation` has the form `{rank, score, confidence, reasons[]}`. It's present
when the saved frame was one of the ranked candidates.

## state.json

```json
{ "sessionId": "…", "currentIndex": 12, "updatedAt": "…",
  "decisions": { "/path/IMG_1.HEIC": { "status": "selected", "frames": [42], "paths": ["/path/IMG_1_LIVE_F0042.tif"] } } }
```

On launch the app resumes from the first undecided photo (or one flagged for
review).

## Plugin behaviour

1. **Catch up.** Import events newer than the last `seq` stored in the plugin's
   prefs. This covers Lightroom quitting while the app was still open.
2. **Launch.** Write `session.json`, then launch the app.
3. **Follow.** Poll every 0.5 s. Each batch of new events is applied in **one**
   `catalog:withWriteAccessDo` transaction: add the file (skipped if
   `findPhotoByPath` already knows it), stack it under the original, set the
   metadata fields, and optionally copy rating, label, keywords and develop
   settings (crop excluded).
4. **Stop** on `finished`, when the app process disappears (`kill -0 pid` fails),
   when it never sends `ready` within 45 s, or when the user cancels the progress
   bar. In every case, running the command again resumes.
