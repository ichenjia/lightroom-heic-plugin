#!/usr/bin/env python3
"""Batch throughput / memory benchmark for LiveKeySelector (headless).

Creates N hard-linked copies of a benchmark Live Photo pair (distinct paths, so
the analysis cache treats them as distinct photos), runs the real selector app
headless in automatic mode, then runs it again to measure the cached path.

    python3 tools/bench/batch_bench.py --clip build/bench/IMG_B001 --count 500 --out docs/benchmarks/batch-500.json

Reports measured numbers only; nothing is extrapolated unless --count < 500,
in which case the extrapolation is labelled as such.
"""
import argparse
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SELECTOR = os.path.join(ROOT, "HEICLive.lrplugin/bin/LiveKeySelector.app/Contents/MacOS/LiveKeySelector")


def run_selector(session, script):
    t0 = time.time()
    p = subprocess.run(["/usr/bin/time", "-l", SELECTOR, "--session", session, "--script", script],
                       capture_output=True, text=True)
    wall = time.time() - t0
    m = re.search(r"(\d+)\s+maximum resident set size", p.stderr)
    return wall, (int(m.group(1)) / 1048576 if m else None), p.returncode


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--clip", required=True, help="path prefix of a .HEIC/.MOV pair, e.g. build/bench/IMG_B001")
    ap.add_argument("--count", type=int, default=500)
    ap.add_argument("--out")
    args = ap.parse_args()

    work = tempfile.mkdtemp(prefix="lks-batch-")
    lib, dest, cache = (os.path.join(work, d) for d in ("lib", "dest", "cache"))
    for d in (lib, dest, cache):
        os.makedirs(d)
    photos = []
    for i in range(args.count):
        stem = f"IMG_{i:04d}"
        os.link(args.clip + ".HEIC", os.path.join(lib, stem + ".HEIC"))
        os.link(args.clip + ".MOV", os.path.join(lib, stem + ".MOV"))
        photos.append({"id": str(i), "path": os.path.join(lib, stem + ".HEIC")})

    def session(name):
        s = {"protocolVersion": 1, "sessionId": name, "photos": photos, "workflow": "auto",
             "output": {"format": "jpeg", "quality": 0.9, "destination": dest},
             "eventsPath": os.path.join(work, name + ".events.jsonl"), "statePath": os.path.join(work, name + ".state.json"),
             "cacheDir": cache}
        path = os.path.join(work, name + ".json")
        json.dump(s, open(path, "w"))
        return path, s["eventsPath"]

    script = os.path.join(work, "script.json")
    json.dump({"default": "auto"}, open(script, "w"))

    report = {"machine": {"cpu": subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip(),
                          "memoryGB": int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) / 2**30,
                          "macOS": platform.mac_ver()[0]},
              "clip": {"path": args.clip}, "count": args.count, "mode": "headless, sequential, automatic selection, JPEG output"}
    tl = json.loads(subprocess.run([os.path.join(ROOT, "HEICLive.lrplugin/bin/heictool"), "timeline", args.clip + ".HEIC"],
                                   capture_output=True, text=True).stdout)
    report["clip"].update({"frames": tl.get("frameCount"), "video": tl.get("format"), "still": [tl.get("stillWidth"), tl.get("stillHeight")]})

    for phase in ("cold", "cached"):
        s, events = session(phase)
        wall, rss, code = run_selector(s, script)
        ev = [json.loads(l) for l in open(events)]
        per = [e["timing"]["totalMs"] for e in ev if e["type"] == "progress" and e.get("timing")]
        decisions = {}
        for e in ev:
            if e["type"] in ("selected", "keptOriginal", "needsReview", "error", "skipped"):
                decisions[e["type"]] = decisions.get(e["type"], 0) + 1
        mem_curve = [e["peakMemoryMB"] for e in ev if e["type"] == "progress"]
        rss_curve = [e.get("residentMemoryMB") for e in ev if e["type"] == "progress" and e.get("residentMemoryMB")]
        report[phase] = {
            "exitCode": code, "wallSeconds": round(wall, 1), "photosPerMinute": round(args.count / wall * 60, 1),
            "perPhotoMs": {"median": round(statistics.median(per), 1), "p95": round(sorted(per)[int(len(per) * 0.95) - 1], 1),
                           "max": round(max(per), 1)} if per else None,
            "peakRSSMB": round(rss, 1) if rss else None,
            "peakMemoryAfterPhotoMB": {"first": mem_curve[0] if mem_curve else None,
                                       "middle": mem_curve[len(mem_curve) // 2] if mem_curve else None,
                                       "last": mem_curve[-1] if mem_curve else None},
            "residentMemoryAfterPhotoMB": {f"photo{k + 1}": rss_curve[k] for k in
                                           sorted({0, len(rss_curve) // 4, len(rss_curve) // 2, 3 * len(rss_curve) // 4, len(rss_curve) - 1})}
            if rss_curve else None,
            "decisions": decisions,
        }
        if args.count < 500:
            report[phase]["extrapolated500Seconds"] = round(wall / args.count * 500, 1)
        print(phase, json.dumps(report[phase]))
        if phase == "cold":
            shutil.rmtree(dest)
            os.makedirs(dest)
    report["cacheBytes"] = sum(os.path.getsize(os.path.join(cache, f)) for f in os.listdir(cache))
    shutil.rmtree(work, ignore_errors=True)
    if args.out:
        os.makedirs(os.path.dirname(args.out), exist_ok=True)
        json.dump(report, open(args.out, "w"), indent=2)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
