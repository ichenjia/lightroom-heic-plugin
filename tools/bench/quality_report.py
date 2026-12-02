#!/usr/bin/env python3
"""Reproducible Live Photo frame-quality comparison (docs/live-photo-quality-research.md).

Renders of the same moment:
  A  original still (HEIC/JPEG)                     --still
  B  alternative key photo exported from Photos     --apple   (optional; see the research doc)
  C  v1 extraction (legacy pipeline, 8-bit JPEG — the plugin's previous default)
  D  v2 extraction (native YCbCr decode, 16-bit TIFF, source colour space)
  E  FFmpeg extraction (independent reference; no colour management)

    python3 tools/bench/quality_report.py --still IMG_1234.HEIC --frame 42 [--apple IMG_1234_apple.jpeg] --out report.md
    python3 tools/bench/quality_report.py --synthetic --out docs/benchmarks/quality-synthetic.md

When --apple is given and --frame is not, the frame whose rendering best matches
B (SSIM after alignment) is found automatically within the whole clip.
Pair-wise metrics are computed after spatial alignment at the smaller image's size.
No numbers are invented: every value in the report comes from a tool run.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOL = os.path.join(ROOT, "HEICLive.lrplugin/bin/heictool")


def tool(*args):
    p = subprocess.run([TOOL, *map(str, args)], capture_output=True, text=True)
    d = json.loads(p.stdout)
    if not d.get("ok"):
        raise SystemExit(f"heictool {' '.join(map(str, args))}: {d.get('error')}")
    return d


def ffmpeg_frame(video, n, out):
    # rgb48 PNG: FFmpeg's own YCbCr→RGB (BT.601/709 per stream tags, no ICC, no tone mapping)
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", video, "-vf", f"select=eq(n\\,{n})", "-frames:v", "1",
                    "-pix_fmt", "rgb48be", out], check=True)
    return out


def render_set(still, frame, work, apple=None):
    tl = tool("timeline", still)
    video = tl["video"]
    if frame is None:
        frame = tl["keyIndex"]
    imgs = {"A": still}
    if apple:
        imgs["B"] = apple
    imgs["C"] = tool("extract", still, "--frames", frame, "--out", os.path.join(work, "C"), "--format", "jpeg",
                     "--pipeline", "legacy")["frames"][0]["path"]
    imgs["D"] = tool("extract", still, "--frames", frame, "--out", os.path.join(work, "D"), "--format", "tiff16")["frames"][0]["path"]
    imgs["E"] = ffmpeg_frame(video, frame, os.path.join(work, "E.png"))
    return tl, frame, imgs


def find_apple_frame(still, apple, work):
    """Frame of the clip that best matches Apple's exported key photo."""
    tl = tool("timeline", still)
    thumbs = tool("thumbs", still, "--out", os.path.join(work, "match"), "--size", "384")["frames"]
    best = None
    for t in thumbs:
        c = tool("compare", apple, t["path"])
        if best is None or c["ssim"] > best[1]:
            best = (t["index"], c["ssim"])
    return best, tl


LABELS = {"A": "Original still", "B": "Apple Photos key photo", "C": "v1 extraction (legacy, 8-bit JPEG)",
          "D": "v2 extraction (16-bit TIFF)", "E": "FFmpeg reference"}


def report(title, tl, frame, imgs, note=""):
    lines = [f"## {title}", ""]
    if note:
        lines += [note, ""]
    fmt = tl.get("format", {})
    lines += [f"Video: {fmt.get('width')}×{fmt.get('height')} {fmt.get('codec')} {fmt.get('bitsPerComponent')}-bit"
              f"{' HDR ' + fmt.get('hdrTransfer', '') if fmt.get('isHDR') else ' SDR'}, frame {frame} "
              f"(key frame {tl.get('keyIndex')}).", ""]
    lines += ["| | Image | Pixels | Bit depth | Profile | Sharpness | HF energy ≥1/8 cy/px | Clipped hi | Noise σ | Distinct luma levels | Peak linear |",
              "|---|---|---|---|---|---|---|---|---|---|---|"]
    per = {}
    for k, path in imgs.items():
        m = tool("measure", path)
        per[k] = m
        mm = m["metrics"]
        lines.append(f"| {k} | {LABELS[k]} | {m['width']}×{m['height']} | {m.get('bitDepth')} | {m.get('colorProfile') or '–'} | "
                     f"{mm['sharpness']} | {mm['spectrum'].get('highFrequencyFraction', '–')} | {mm['clippedHighlights']} | "
                     f"{mm['noiseSigma']} | {mm['distinctLumaLevels16']} | {m['headroom'].get('maxLinear', '–')} |")
    lines += ["", "Pair-wise (aligned, at the smaller image's resolution):", "",
              "| Pair | Alignment | PSNR dB | SSIM | Mean ΔE76 |", "|---|---|---|---|---|"]
    pairs = [("C", "D"), ("D", "E"), ("C", "E"), ("A", "D")]
    if "B" in imgs:
        pairs = [("B", "C"), ("B", "D"), ("B", "E"), ("A", "B")] + pairs
    for a, b in pairs:
        c = tool("compare", imgs[a], imgs[b])
        lines.append(f"| {a} vs {b} | {c['alignment']} | {c['psnr']} | {c['ssim']} | {c['meanDeltaE76']} |")
    lines.append("")
    return "\n".join(lines), per


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--still")
    ap.add_argument("--apple")
    ap.add_argument("--frame", type=int)
    ap.add_argument("--synthetic", action="store_true")
    ap.add_argument("--fixtures", default=os.path.join(ROOT, "build/fixtures"))
    ap.add_argument("--out")
    args = ap.parse_args()
    work = tempfile.mkdtemp(prefix="lks-quality-")
    out = ["# Live Photo frame quality report", ""]
    try:
        if args.synthetic:
            out += ["**Synthetic fixtures** — these validate the measurement pipeline and the v1→v2 pipeline differences. "
                    "They say nothing about Apple's Key Photo rendering (column B needs a real Photos export).", ""]
            for name, frame, note in [
                ("live.HEIC", 12, "8-bit H.264, BT.709 SDR, 90° rotation."),
                ("hdr.HEIC", 5, "10-bit HEVC, BT.2020 HLG (iPhone-style HDR video)."),
                ("analysis.HEIC", 12, "8-bit HEVC, textured scene."),
            ]:
                tl, frame, imgs = render_set(os.path.join(args.fixtures, name), frame, os.path.join(work, name))
                text, _ = report(name, tl, frame, imgs, note + " Column A is an unrelated synthetic still (not the same scene), "
                                 "so A-vs-frame metrics are not meaningful here.")
                out.append(text)
        else:
            if not args.still:
                ap.error("--still or --synthetic is required")
            frame, note = args.frame, ""
            if args.apple and frame is None:
                (frame, s), _ = find_apple_frame(args.still, args.apple, work)
                note = f"Apple's key photo best matches frame {frame} (SSIM {s:.4f} on 384-px thumbnails)."
            tl, frame, imgs = render_set(args.still, frame, work, args.apple)
            text, _ = report(os.path.basename(args.still), tl, frame, imgs, note)
            out.append(text)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    md = "\n".join(out)
    if args.out:
        os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
        open(args.out, "w").write(md)
    print(md)


if __name__ == "__main__":
    sys.exit(main())
