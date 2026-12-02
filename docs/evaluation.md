# Evaluating recommendations

The recommendation engine hasn't been validated on real iPhone Live Photos with
human preferences. This page describes the harness that does that, and what's
outstanding.

## What is validated today

The synthetic fixtures (`tests/fixtures`) have known construction: blur radius per
frame, two distinct scenes, and over-exposed frames. Automated tests check the
following:

- Sharpness ranking follows the blur plan: blur 0 > 2 > 3 > 4 (mean Laplacian
  variance).
- The best frame is sharp and well exposed, and the blurriest segment is never
  recommended.
- Candidates cover both scenes and are at least 2 frames apart.
- Explanations match measurements. Over-exposed candidates carry a clipping
  warning, and clips without faces never produce eye or face claims.
- Thresholds work: a high `minImprovement` keeps the original.
- The cache hits, invalidates on file change, and is bounded.

**Not validated:** faces, eyes, smiles, groups and saliency on real people. The
synthetic fixtures contain no faces, because drawing faces Vision would detect
reliably isn't credible test data. The eye-openness and smile geometry has unit
tests on landmark point sets, but no accuracy figure.

## Building a real dataset

1. Export Live Photo pairs with *Export Unmodified Original* (HEIC + MOV). Cover
   these categories with at least 20 each: `portrait`, `children`, `group`,
   `blink`, `action`, `landscape`, `lowlight`, `motionblur`, `hdr`, `nopeople`.
2. Have one or more reviewers go through every frame (the selector's **manual**
   workflow is fine). For each Live Photo, record:
   - `humanBest`: the frame(s) they would pick;
   - `acceptable`: other frames they'd be happy with;
   - `originalIsBest`: whether they'd keep the original still;
   - `blink`: `{frame: true/false}` for several frames, if people are present;
   - `sharpnessOrder`: 3–5 frames from sharpest to softest, optional.
3. Save `labels.json` next to the photos (schema in `tools/eval/evaluate.py`).
4. Run:

   ```sh
   python3 tools/eval/evaluate.py --dataset /path/to/dataset --out report.json --tolerance 2
   ```

## Metrics reported

| Metric | Definition |
|---|---|
| Top-1 acceptance | best recommendation ∈ acceptable, or within ±tolerance of a human pick |
| Top-3 acceptance | any of the first 3 recommendations is acceptable |
| Agreement | best within ±tolerance of `humanBest` |
| False recommendations | automatic workflow proposed an alternative where `originalIsBest` |
| Blink accuracy | `faces` eye state vs labels, over labelled frames with a detected face |
| Sharpness ranking | Kendall τ between `sharpnessOrder` and measured sharpness |
| Diversity | candidates per photo, time span covered |
| Time / memory | wall time per photo (cold cache), peak RSS |

Results are broken down per category.

## Outstanding validation

- Human-labelled real dataset: none yet. Every accuracy number for faces, eyes,
  expressions, groups and action is outstanding.
- The eye-openness threshold (0.17 eye height ÷ width) and smile heuristic need
  calibrating against labelled blinks and smiles.
- Confidence tiers are rule-based. They should be checked against acceptance
  rates (e.g. "high" should be accepted ≥ 90% of the time) before being described
  in stronger terms.
- Performance on real clips with faces. Benchmarks use synthetic clips; the
  forced-face-pass timing is an upper-bound estimate for the face path.
