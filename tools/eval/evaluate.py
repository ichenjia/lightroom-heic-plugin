#!/usr/bin/env python3
"""Recommendation evaluation harness (docs/evaluation.md).

    python3 tools/eval/evaluate.py --dataset DIR [--out report.json] [--tolerance 2] [--mode auto]

DIR contains Live Photo pairs and a labels.json written by human reviewers:

{
  "items": [
    {
      "still": "IMG_0001.HEIC",              # relative to DIR (paired .MOV next to it)
      "category": "portrait",                # portrait | children | group | blink | action | landscape | lowlight | motionblur | hdr | nopeople
      "humanBest": [42],                     # frame(s) the reviewer would choose (any one counts)
      "acceptable": [40, 41, 42, 43],        # optional: frames the reviewer would also accept
      "originalIsBest": false,               # optional: reviewer prefers the original still
      "blink": {"12": true, "42": false},    # optional: frame -> any eye closed?
      "sharpnessOrder": [42, 30, 12]         # optional: frames from sharpest to softest
    }
  ]
}

Metrics: top-1 / top-3 acceptance, agreement with humanBest, false recommendations
(alternative proposed where originalIsBest), blink detection accuracy, sharpness
ranking agreement (Kendall tau), candidate diversity, time per photo, peak memory.
The harness only reports what it measures; with --synthetic-labels it labels the
dataset as synthetic.
"""
import argparse
import itertools
import json
import os
import statistics
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOL = os.path.join(ROOT, "HEICLive.lrplugin/bin/heictool")


def tool(*args):
    p = subprocess.run([TOOL, *map(str, args)], capture_output=True, text=True)
    return json.loads(p.stdout)


def kendall_tau(order, scores):
    pairs = list(itertools.combinations(order, 2))
    if not pairs:
        return None
    agree = sum(1 for a, b in pairs if scores.get(a, 0) > scores.get(b, 0))
    disagree = sum(1 for a, b in pairs if scores.get(a, 0) < scores.get(b, 0))
    return (agree - disagree) / len(pairs)


def evaluate(dataset, tolerance, mode, cache):
    labels = json.load(open(os.path.join(dataset, "labels.json")))
    rows = []
    for item in labels["items"]:
        still = os.path.join(dataset, item["still"])
        args = ["analyze", still, "--mode", mode, "--include-frames"]
        args += ["--cache", cache] if cache else ["--no-cache"]
        t0 = time.time()
        a = tool(*args)
        wall = time.time() - t0
        if not a.get("ok"):
            rows.append({"still": item["still"], "category": item.get("category"), "error": a.get("error")})
            continue
        r = a["result"]
        recs = [x["index"] for x in r["recommendations"]]
        human = item.get("humanBest", [])
        acceptable = set(item.get("acceptable", [])) | {h + d for h in human for d in range(-tolerance, tolerance + 1)}
        row = {
            "still": item["still"], "category": item.get("category"), "best": r["best"], "recommendations": recs,
            "decision": r["decision"]["action"], "confidence": r["confidence"],
            "top1": r["best"] in acceptable if acceptable else None,
            "top3": any(x in acceptable for x in recs[:3]) if acceptable else None,
            "agreement": (min(abs(r["best"] - h) for h in human) <= tolerance) if human else None,
            "falseRecommendation": (r["decision"]["action"] == "alternative") if item.get("originalIsBest") else None,
            "seconds": round(wall, 3), "peakMemoryMB": a.get("peakMemoryMB"),
        }
        offsets = sorted(x["offset"] for x in r["recommendations"])
        row["diversity"] = {"count": len(recs), "minGapSeconds": round(min((b - a2) for a2, b in zip(offsets, offsets[1:])), 3)
                            if len(offsets) > 1 else None, "spanSeconds": round(offsets[-1] - offsets[0], 3) if offsets else 0}
        if item.get("sharpnessOrder"):
            sharp = {f["index"]: f.get("fineSharpness", f["sharpness"]) for f in a.get("frames", [])}
            row["sharpnessTau"] = kendall_tau(item["sharpnessOrder"], sharp)
        if item.get("blink"):
            frames = ",".join(item["blink"].keys())
            f = tool("faces", still, "--frames", frames)
            correct = total = 0
            for fr in f.get("frames", []):
                truth = item["blink"][str(fr["index"])]
                eyes = [x.get("eyesOpen") for x in fr["faces"] if x.get("eyesOpen") is not None]
                if not eyes:
                    continue
                total += 1
                correct += int((not all(eyes)) == truth)
            row["blink"] = {"correct": correct, "evaluated": total, "labelled": len(item["blink"])}
        rows.append(row)
    return labels, rows


def summarize(rows):
    ok = [r for r in rows if "error" not in r]

    def rate(key):
        v = [r[key] for r in ok if r.get(key) is not None]
        return {"rate": round(sum(v) / len(v), 3), "n": len(v)} if v else None

    blink_c = sum(r["blink"]["correct"] for r in ok if r.get("blink"))
    blink_n = sum(r["blink"]["evaluated"] for r in ok if r.get("blink"))
    taus = [r["sharpnessTau"] for r in ok if r.get("sharpnessTau") is not None]
    secs = [r["seconds"] for r in ok]
    cats = {}
    for r in ok:
        cats.setdefault(r["category"], []).append(r)
    return {
        "photos": len(rows), "errors": len(rows) - len(ok),
        "top1Acceptance": rate("top1"), "top3Acceptance": rate("top3"), "agreementWithHuman": rate("agreement"),
        "falseRecommendationRate": rate("falseRecommendation"),
        "blinkAccuracy": {"rate": round(blink_c / blink_n, 3), "n": blink_n} if blink_n else None,
        "sharpnessKendallTau": {"mean": round(statistics.mean(taus), 3), "n": len(taus)} if taus else None,
        "diversity": {"meanCandidates": round(statistics.mean(r["diversity"]["count"] for r in ok), 2),
                      "meanSpanSeconds": round(statistics.mean(r["diversity"]["spanSeconds"] for r in ok), 3)} if ok else None,
        "secondsPerPhoto": {"median": round(statistics.median(secs), 3), "max": round(max(secs), 3)} if secs else None,
        "peakMemoryMB": max((r.get("peakMemoryMB") or 0) for r in ok) if ok else None,
        "byCategory": {c: {"n": len(v), "top1": rate_of(v, "top1"), "top3": rate_of(v, "top3")} for c, v in cats.items()},
    }


def rate_of(rows, key):
    v = [r[key] for r in rows if r.get(key) is not None]
    return round(sum(v) / len(v), 3) if v else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dataset", required=True)
    ap.add_argument("--tolerance", type=int, default=2, help="frames either side of a human pick that still count")
    ap.add_argument("--mode", default="auto")
    ap.add_argument("--cache", help="analysis cache dir (default: no cache, so timings are cold)")
    ap.add_argument("--out")
    args = ap.parse_args()
    labels, rows = evaluate(args.dataset, args.tolerance, args.mode, args.cache)
    report = {"dataset": os.path.abspath(args.dataset), "synthetic": bool(labels.get("synthetic")),
              "datasetNote": labels.get("note", ""), "tolerance": args.tolerance, "mode": args.mode,
              "summary": summarize(rows), "items": rows}
    if args.out:
        os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
        json.dump(report, open(args.out, "w"), indent=2)
    print(json.dumps(report["summary"], indent=2))


if __name__ == "__main__":
    sys.exit(main())
