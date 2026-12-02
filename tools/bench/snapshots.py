#!/usr/bin/env python3
"""Renders README screenshots of LiveKeySelector from the synthetic fixtures
(snapshot mode: off-screen render of the real UI, then exit)."""
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
APP = os.path.join(ROOT, "HEICLive.lrplugin/bin/LiveKeySelector.app/Contents/MacOS/LiveKeySelector")
FIX = os.path.join(ROOT, "build/fixtures")
OUT = os.path.join(ROOT, "docs/images")


def shot(name, photos, workflow, extra):
    work = tempfile.mkdtemp(prefix="lks-snap-")
    try:
        lib = os.path.join(work, "Live Photos")
        os.makedirs(lib)
        for n in os.listdir(FIX):
            if n.endswith((".HEIC", ".MOV")):
                shutil.copy(os.path.join(FIX, n), lib)
        session = {"protocolVersion": 1, "sessionId": name, "workflow": workflow,
                   "photos": [{"id": str(i), "path": os.path.join(lib, p)} for i, p in enumerate(photos)],
                   "eventsPath": os.path.join(work, "events.jsonl"), "statePath": os.path.join(work, "state.json"),
                   "cacheDir": os.path.join(work, "cache")}
        sp = os.path.join(work, "session.json")
        json.dump(session, open(sp, "w"))
        out = os.path.join(OUT, name + ".png")
        subprocess.run([APP, "--session", sp, "--snapshot", out, *extra], timeout=120, capture_output=True)
        print(out, os.path.exists(out))
    finally:
        shutil.rmtree(work, ignore_errors=True)


os.makedirs(OUT, exist_ok=True)
shot("selector-assisted", ["analysis.HEIC", "live.HEIC", "hdr.HEIC"], "assisted", ["--scores"])
shot("selector-compare", ["analysis.HEIC"], "assisted", ["--compare"])
shot("selector-automatic", ["analysis.HEIC", "vfr.HEIC", "live.HEIC", "hdr.HEIC", "renamed.HEIC", "plain.HEIC"], "auto", ["--summary"])
