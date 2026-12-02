#!/usr/bin/env python3
"""Builds a SYNTHETIC evaluation dataset from the test fixtures, with labels
derived from how the fixtures were constructed (blur / exposure plan). It only
validates the evaluation harness mechanics and the technical-quality criteria;
it is not evidence of real-world recommendation quality (no faces, no people).

    python3 tools/eval/make_synthetic_dataset.py build/eval-synthetic
    python3 tools/eval/evaluate.py --dataset build/eval-synthetic --out docs/benchmarks/eval-synthetic.json
"""
import json
import os
import shutil
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
FIX = os.path.join(ROOT, "build/fixtures")


def main(out):
    os.makedirs(out, exist_ok=True)
    meta = json.load(open(os.path.join(FIX, "meta.json")))
    plan = meta["analysisPlan"]
    for n in ("analysis.HEIC", "analysis.MOV"):
        shutil.copy(os.path.join(FIX, n), out)
    sharp_ok = [p["index"] for p in plan if p["blur"] == 0 and p["gain"] == 1]
    order = [12, 33, 20, 42, 5]   # blur 0, 0, 2, 3, 4 (construction order)
    labels = {
        "synthetic": True,
        "note": "Labels derived from the fixture construction plan (blur radius / over-exposure), not human judgement.",
        "items": [{
            "still": "analysis.HEIC", "category": "motionblur",
            "humanBest": [12, 35], "acceptable": sharp_ok,
            "sharpnessOrder": order,
        }],
    }
    json.dump(labels, open(os.path.join(out, "labels.json"), "w"), indent=2)
    print(f"synthetic dataset written to {out}")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "build/eval-synthetic"))
