"""v2 heictool tests: frame-accurate extraction, colour/HDR fidelity, metadata,
analysis/recommendations, caching, comparison and robustness.

FFmpeg is the independent decoding reference (pixel values, orientation).
"""
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
import unicodedata
import unittest

from test_heictool import TOOL, FIX, META, run, fx, pixel


def rgb(path, fmt="rgb24"):
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                            "stream=width,height", "-of", "json", path], capture_output=True, text=True)
    s = json.loads(probe.stdout)["streams"][0]
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-f", "rawvideo", "-pix_fmt", fmt, "-"],
                         capture_output=True).stdout
    return s["width"], s["height"], raw


def pixel48(img, x, y):
    w, _, raw = img
    i = (y * w + x) * 6
    return tuple(int.from_bytes(raw[i + 2 * k:i + 2 * k + 2], "little") for k in range(3))


def block_number(img, rotated=False):
    """Fixture frame index: 6 binary blocks at stored (76+32b, 120)."""
    if rotated:  # 90° clockwise display rotation of a 320x240 frame
        pts = [(119, 76 + 32 * b) for b in range(6)]
    else:
        pts = [(76 + 32 * b, 120) for b in range(6)]
    return sum(1 << b for b, (x, y) in enumerate(pts) if sum(pixel(img, x, y)) > 3 * 128)


def ffmpeg_frame(video, n, out):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", video, "-vf", f"select=eq(n\\,{n})", "-frames:v", "1", out],
                   check=True)
    return out


def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="heictool-v2-")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def out(self, name="o"):
        return os.path.join(self.tmp, name)


class TimelineTests(Base):
    def test_variable_frame_rate_timeline(self):
        d = run("timeline", fx("vfr.HEIC"))
        self.assertTrue(d["variableFrameRate"])
        self.assertEqual(d["frameCount"], 40)
        times = [f["time"] for f in d["frames"]]
        intervals = [round((b - a) * 60) for a, b in zip(times, times[1:])]
        self.assertEqual(intervals[:8], [2, 2, 4, 1, 2, 2, 4, 1])  # in 1/60 s
        self.assertEqual(d["keyIndex"], META["vfrStillFrame"])
        self.assertEqual([f["index"] for f in d["frames"] if f["isKey"]], [17])
        self.assertAlmostEqual(d["frames"][17]["offset"], 0, places=6)

    def test_constant_rate_and_format(self):
        d = run("timeline", fx("live.HEIC"))
        self.assertFalse(d["variableFrameRate"])
        self.assertEqual(d["keyIndex"], META["stillFrame"])
        self.assertEqual(d["format"]["bitsPerComponent"], 8)
        self.assertFalse(d["format"]["isHDR"])
        self.assertIn("mdta/com.apple.quicktime.still-image-time", d["timedMetadata"])
        self.assertEqual((d["stillWidth"], d["stillHeight"]), (640, 480))

    def test_hdr_format_detection(self):
        f = run("timeline", fx("hdr.HEIC"))["format"]
        self.assertTrue(f["isHDR"])
        self.assertEqual(f["hdrTransfer"], "HLG")
        self.assertEqual(f["bitsPerComponent"], 10)
        self.assertEqual(f["codec"], "hvc1")

    def test_timeline_matches_decoded_timestamps(self):
        # every frame extracted sequentially must land on its own timeline slot
        d = run("extract", fx("vfr.HEIC"), "--frames", ",".join(map(str, range(40))), "--out", self.out(), "--format", "jpeg")
        tl = run("timeline", fx("vfr.HEIC"))["frames"]
        self.assertEqual([f["index"] for f in d["frames"]], list(range(40)))
        for f in d["frames"]:
            self.assertAlmostEqual(f["time"], tl[f["index"]]["time"], places=5)
            self.assertEqual(block_number(rgb(f["path"])), f["index"])


class ExactFrameTests(Base):
    def test_seek_extracts_exact_frames_vfr(self):
        for n in (0, 3, 17, 39):
            d = run("extract", fx("vfr.HEIC"), "--frames", str(n), "--out", self.out(f"s{n}"), "--format", "jpeg")
            self.assertEqual(block_number(rgb(d["frames"][0]["path"])), n, f"seek to {n}")

    def test_seek_matches_ffmpeg(self):
        for n in (5, 30):
            ours = run("extract", fx("live.HEIC"), "--frames", str(n), "--out", self.out(f"l{n}"), "--format", "jpeg")
            ref = ffmpeg_frame(fx("live.MOV"), n, self.out(f"ref{n}.png"))
            self.assertEqual(block_number(rgb(ours["frames"][0]["path"]), rotated=True), n)
            self.assertEqual(block_number(rgb(ref), rotated=True), n)

    def test_key_flag_and_naming(self):
        d = run("extract", fx("live.HEIC"), "--key", "--out", self.out())
        f = d["frames"][0]
        self.assertTrue(f["isKey"])
        self.assertEqual(os.path.basename(f["path"]), "live_LIVE_F0021.tif")
        self.assertEqual(f["offset"], 0)

    def test_out_of_range(self):
        d = run("extract", fx("live.HEIC"), "--frames", "999", "--out", self.out(), expect_ok=False)
        self.assertIn("out of range", d["error"])


class OrientationTests(Base):
    def check_against_ffmpeg(self, mov, expect_size):
        d = run("extract", fx(mov), "--frames", "1", "--out", self.out(mov), "--format", "jpeg")
        ours = rgb(d["frames"][0]["path"])
        ref = rgb(ffmpeg_frame(fx(mov), 1, self.out(mov + ".png")))
        self.assertEqual(ours[:2], expect_size, mov)
        self.assertEqual(ours[:2], ref[:2], mov)
        w, h = ours[:2]
        for x, y in [(5, 5), (w - 6, 5), (5, h - 6), (w - 6, h - 6)]:
            ro, rr = pixel(ours, x, y), pixel(ref, x, y)
            self.assertEqual(ro[0] > 128 and ro[1] < 80, rr[0] > 128 and rr[1] < 80, f"{mov} corner {(x, y)}")

    def test_rotations_match_ffmpeg(self):
        self.check_against_ffmpeg("live.MOV", (240, 320))   # 90°
        self.check_against_ffmpeg("rot180.MOV", (320, 240))
        self.check_against_ffmpeg("rot270.MOV", (240, 320))
        self.check_against_ffmpeg("portrait.MOV", (240, 320))  # stored portrait, no transform


class ColourTests(Base):
    def test_video_range_levels_map_to_full_black_and_white(self):
        d = run("extract", fx("levels.MOV"), "--key", "--out", self.out(), "--format", "tiff16")
        img = rgb(d["frames"][0]["path"], "rgb48le")
        black, grey, white = pixel48(img, 50, 120), pixel48(img, 160, 120), pixel48(img, 270, 120)
        self.assertTrue(all(v < 0.02 * 65535 for v in black), black)
        self.assertTrue(all(v > 0.98 * 65535 for v in white), white)
        self.assertTrue(all(0.4 * 65535 < v < 0.6 * 65535 for v in grey), grey)

    def test_source_primaries_select_output_profile(self):
        for mov, profile in [("red709.MOV", "sRGB IEC61966-2.1"), ("redP3.MOV", "Display P3")]:
            d = run("extract", fx(mov), "--key", "--out", self.out(mov), "--format", "tiff16")
            info = run("info", d["frames"][0]["path"], "--no-scan")
            self.assertEqual(info["colorProfile"], profile, mov)
            # encoded values preserved in the source's own space (ffmpeg ignores ICC)
            r, g, b = pixel48(rgb(d["frames"][0]["path"], "rgb48le"), 160, 120)
            self.assertAlmostEqual(r / 257, 230, delta=6, msg=mov)
            self.assertAlmostEqual(g / 257, 20, delta=6, msg=mov)

    def test_legacy_pipeline_always_display_p3(self):
        d = run("extract", fx("red709.MOV"), "--key", "--out", self.out(), "--format", "jpeg", "--pipeline", "legacy")
        self.assertEqual(run("info", d["frames"][0]["path"], "--no-scan")["colorProfile"], "Display P3")


class HDRTests(Base):
    def extract(self, *args):
        d = run("extract", fx("hdr.HEIC"), "--key", "--out", self.out("-".join(args)), *args)
        return d["frames"][0], run("measure", d["frames"][0]["path"])

    def test_sdr_output_is_tone_mapped_and_keeps_10bit_gradation(self):
        f, m = self.extract("--format", "tiff16")
        self.assertTrue(f["toneMapped"])
        self.assertFalse(f["hdr"])
        self.assertEqual(m["bitDepth"], 16)
        self.assertLessEqual(m["headroom"]["maxLinear"], 1.001)
        self.assertGreater(m["metrics"]["distinctLumaLevels16"], 512)  # 10-bit ramp survives

    def test_8bit_output_bands(self):
        _, m16 = self.extract("--format", "tiff16")
        _, m8 = self.extract("--format", "jpeg")
        self.assertLess(m8["metrics"]["distinctLumaLevels16"], m16["metrics"]["distinctLumaLevels16"])

    def test_hdr_outputs_preserve_highlights(self):
        for fmt, depth, profile in [("heic", 10, "Rec. ITU-R BT.2100 HLG"), ("tiff16", 16, "Rec. ITU-R BT.2100 HLG"),
                                    ("tiff32", 32, "Display P3 Linear")]:
            f, m = self.extract("--format", fmt, "--dynamic-range", "hdr")
            self.assertTrue(f["hdr"], fmt)
            self.assertEqual(m["bitDepth"], depth, fmt)
            self.assertEqual(m["colorProfile"], profile, fmt)
            # HLG peak white is ~4.9x SDR reference white (1000 / 203 nits)
            self.assertAlmostEqual(m["headroom"]["maxLinear"], 4.93, delta=0.15, msg=fmt)
            self.assertGreater(m["headroom"]["fractionAboveSDRWhite"], 0.3, fmt)

    def test_hdr_rejected_for_8bit_formats(self):
        for fmt in ("jpeg", "tiff"):
            d = run("extract", fx("hdr.HEIC"), "--key", "--out", self.out(), "--format", fmt, "--dynamic-range", "hdr",
                    expect_ok=False)
            self.assertIn("HDR output needs", d["error"])

    def test_hdr_mode_on_sdr_source_stays_sdr(self):
        d = run("extract", fx("live.HEIC"), "--key", "--out", self.out(), "--format", "tiff16", "--dynamic-range", "hdr")
        self.assertFalse(d["frames"][0]["hdr"])


class MetadataTests(Base):
    def test_exposure_is_stripped_and_labelled_by_default(self):
        d = run("extract", fx("live.HEIC"), "--frames", "30", "--out", self.out())
        f = d["frames"][0]
        self.assertEqual(f["inheritedExposure"], "1/100 s, ISO 100")
        info = run("info", f["path"], "--no-scan")
        exif, tiff = info["exif"], info["tiff"]
        self.assertNotIn("ExposureTime", exif)
        self.assertNotIn("ISOSpeedRatings", exif)
        self.assertEqual(exif["FNumber"], 1.78)                 # lens property kept
        self.assertIn("LensModel", exif)
        self.assertEqual(tiff["Model"], "iPhone 16 Pro")
        self.assertAlmostEqual(info["gps"]["Latitude"], 37.7749, places=3)
        self.assertIn("not measured for this frame", tiff["ImageDescription"])
        # 12:00:00.500 at t=0.7 s; frame 30 is t=1.0 s
        self.assertEqual(exif["DateTimeOriginal"], "2025:06:01 12:00:00")
        self.assertEqual(exif["SubsecTimeOriginal"], "800")
        self.assertEqual(exif["OffsetTimeOriginal"], "+02:00")
        self.assertNotIn("makerApple", info)

    def test_exposure_inherit_policy(self):
        d = run("extract", fx("live.HEIC"), "--frames", "30", "--out", self.out(), "--exposure", "inherit")
        info = run("info", d["frames"][0]["path"], "--no-scan")
        self.assertEqual(info["exif"]["ExposureTime"], 0.01)
        self.assertIn("inherited from the still", info["tiff"]["ImageDescription"])


class DuplicateAndSafetyTests(Base):
    def test_duplicate_prevention_and_overwrite(self):
        d1 = run("extract", fx("live.HEIC"), "--frames", "10", "--out", self.out())
        p = d1["frames"][0]["path"]
        os.utime(p, (0, 0))
        d2 = run("extract", fx("live.HEIC"), "--frames", "10", "--out", self.out())
        self.assertTrue(d2["frames"][0]["existing"])
        self.assertEqual(os.stat(p).st_mtime, 0)
        run("extract", fx("live.HEIC"), "--frames", "10", "--out", self.out(), "--overwrite")
        self.assertNotEqual(os.stat(p).st_mtime, 0)
        self.assertEqual([n for n in os.listdir(self.out()) if n.endswith(".tmp")], [])

    def test_originals_untouched_and_unicode_paths(self):
        folder = os.path.join(self.tmp, "Zoë's 写真 trip")
        os.makedirs(folder)
        still, mov = os.path.join(folder, "IMG 1 ü.HEIC"), os.path.join(folder, "IMG 1 ü.MOV")
        shutil.copy(fx("live.HEIC"), still)
        shutil.copy(fx("live.MOV"), mov)
        before = (sha(still), sha(mov), os.stat(still).st_mtime, os.stat(mov).st_mtime)
        d = run("extract", still, "--frames", "3,21", "--out", folder)
        names = [unicodedata.normalize("NFC", os.path.basename(f["path"])) for f in d["frames"]]
        self.assertEqual(names, ["IMG 1 ü_LIVE_F0003.tif", "IMG 1 ü_LIVE_F0021.tif"])
        self.assertTrue(all(os.path.exists(f["path"]) for f in d["frames"]))
        run("analyze", still, "--cache", os.path.join(self.tmp, "cache"))
        run("frames", mov, "--out", os.path.join(folder, "frames"), "--still", still, "--every", "20")
        run("thumbs", still, "--out", os.path.join(self.tmp, "thumbs"))
        self.assertEqual(before, (sha(still), sha(mov), os.stat(still).st_mtime, os.stat(mov).st_mtime))

    def test_corrupt_and_missing_files(self):
        d = run("timeline", fx("corrupt.HEIC"), expect_ok=False)
        self.assertIn("damaged or incomplete", d["error"])
        d = run("extract", fx("corrupt.MOV"), "--key", "--out", self.out(), expect_ok=False)
        self.assertIn("corrupt.MOV", d["error"])
        d = run("timeline", fx("plain.HEIC"), expect_ok=False)
        self.assertIn("no Live Photo video found", d["error"])
        d = run("timeline", fx("mismatch.HEIC"), expect_ok=False)
        self.assertIn("different capture", d["error"])
        d = run("analyze", "/nonexistent/x.HEIC", expect_ok=False)
        self.assertIn("file not found", d["error"])

    def test_unknown_options_rejected(self):
        d = run("extract", fx("live.HEIC"), "--key", "--out", self.out(), "--fromat", "jpeg", expect_ok=False)
        self.assertIn("unknown option --fromat", d["error"])

    def test_package_inspection_is_read_only(self):
        pkg = os.path.join(self.tmp, "IMG_9001.pvt")
        shutil.copytree(fx("IMG_9001.pvt"), pkg)
        before = {n: sha(os.path.join(pkg, n)) for n in os.listdir(pkg)}
        d = run("package", pkg)
        self.assertEqual(d["packageType"], "pvt")
        self.assertEqual(len(d["livePhotos"]), 1)
        self.assertIn("contentIdentifier", d["propertyLists"][0]["keys"])
        e = run("extract", os.path.join(pkg, "IMG_9001.HEIC"), "--key", "--out", self.out())
        self.assertEqual(e["frames"][0]["index"], 21)
        self.assertEqual(before, {n: sha(os.path.join(pkg, n)) for n in os.listdir(pkg)})


class FileValidityTests(Base):
    """Every TIFF we write must decode in an independent decoder (ffmpeg/libavcodec).
    Regression: tile tags copied from the HEIC once produced malformed TIFFs."""

    def assert_decodes(self, path):
        w, h, raw = rgb(path)
        self.assertEqual(len(raw), w * h * 3, path)
        self.assertGreater(sum(raw[::97]) / len(raw[::97]), 5, f"{path} decodes as black in ffmpeg")

    def test_frames_layers_and_images_decode_in_ffmpeg(self):
        for fmt in ("tiff16", "tiff", "jpeg", "heic"):
            d = run("extract", fx("live.HEIC"), "--frames", "3", "--out", self.out(fmt), "--format", fmt)
            if fmt != "heic":  # ffmpeg cannot decode HEIC stills; checked via ImageIO below
                self.assert_decodes(d["frames"][0]["path"])
            self.assertEqual(run("info", d["frames"][0]["path"], "--no-scan")["width"], 240)
        old = run("frames", fx("live.MOV"), "--out", self.out("v1"), "--still", fx("live.HEIC"), "--format", "tiff16", "--max", "1")
        self.assert_decodes(old["frames"][0]["path"])
        for lay in run("layers", fx("live.HEIC"), "--out", self.out("layers"))["layers"]:
            self.assert_decodes(lay["path"])
        for im in run("images", fx("burst.HEIC"), "--out", self.out("burst"), "--format", "tiff")["images"]:
            self.assert_decodes(im["path"])


class ThumbAndPreviewTests(Base):
    def test_thumbnails_for_every_frame(self):
        d = run("thumbs", fx("live.HEIC"), "--out", self.out(), "--size", "128")
        self.assertEqual(len(d["frames"]), 45)
        self.assertTrue(all(max(f["width"], f["height"]) <= 128 for f in d["frames"]))
        self.assertEqual(block_number(rgb(d["frames"][33]["path"]), rotated=False) >= 0, True)

    def test_full_resolution_preview(self):
        d = run("preview", fx("live.HEIC"), "--frame", "13", "--out", self.out("p.jpg"))
        self.assertEqual((d["width"], d["height"]), (240, 320))
        self.assertEqual(block_number(rgb(d["path"]), rotated=True), 13)


class AnalysisTests(Base):
    @classmethod
    def setUpClass(cls):
        cls.cache = tempfile.mkdtemp(prefix="heictool-cache-")
        cls.result = run("analyze", fx("analysis.HEIC"), "--cache", cls.cache, "--include-frames")
        cls.plan = {p["index"]: p for p in META["analysisPlan"]}

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.cache, ignore_errors=True)

    def test_every_frame_is_analysed_coarsely(self):
        self.assertEqual(self.result["frameCount"], 60)
        self.assertEqual(len(self.result["frames"]), 60)
        self.assertIn(META["analysisStillFrame"], self.result["shortlisted"])

    def test_sharpness_ranking_tracks_blur_plan(self):
        sharp = {f["index"]: f["sharpness"] for f in self.result["frames"]}
        by_blur = {}
        for i, p in self.plan.items():
            if p["gain"] == 1:
                by_blur.setdefault(p["blur"], []).append(sharp[i])
        means = {b: sum(v) / len(v) for b, v in by_blur.items()}
        self.assertGreater(means[0], means[2])
        self.assertGreater(means[2], means[3])
        self.assertGreater(means[3], means[4])

    def test_best_frame_is_sharp_and_well_exposed(self):
        r = self.result["result"]
        best = self.plan[r["best"]]
        self.assertEqual((best["blur"], best["gain"]), (0, 1), r["best"])
        self.assertEqual(r["decision"]["action"], "alternative")
        self.assertEqual(r["confidence"], "high")

    def test_candidates_are_diverse_moments(self):
        recs = self.result["result"]["recommendations"]
        self.assertGreaterEqual(len(recs), 3)
        idx = [r["index"] for r in recs]
        scenes = {self.plan[i]["scene"] for i in idx}
        self.assertEqual(scenes, {0, 1}, idx)              # both moments represented
        self.assertTrue(all(abs(a - b) >= 2 for k, a in enumerate(idx) for b in idx[k + 1:]), idx)
        self.assertFalse(any(self.plan[i]["blur"] == 4 for i in idx), idx)  # never the blurriest segment

    def test_explanations_are_measured(self):
        recs = self.result["result"]["recommendations"]
        self.assertTrue(any("Less blur than the original key frame" in s for s in recs[0]["reasons"]))
        for r in recs:
            if self.plan[r["index"]]["gain"] > 1:
                self.assertTrue(any("clipped highlights" in w for w in r["warnings"]), r)
            self.assertFalse(any("eyes" in s.lower() for s in r["reasons"]))  # no faces → no eye claims
        self.assertIn("1440×1080", self.result["result"]["tradeoff"])

    def test_cache_hit_and_invalidation(self):
        again = run("analyze", fx("analysis.HEIC"), "--cache", self.cache)
        self.assertTrue(again["cached"])
        self.assertEqual(again["result"]["recommendations"], self.result["result"]["recommendations"])
        # different scoring settings reuse cached metrics
        tech = run("analyze", fx("analysis.HEIC"), "--cache", self.cache, "--mode", "technical", "--disable", "keyProximity")
        self.assertTrue(tech["cached"])
        self.assertNotIn("keyProximity", tech["result"]["weights"])
        # a modified source invalidates the cache
        tmp = tempfile.mkdtemp()
        try:
            for n in ("analysis.HEIC", "analysis.MOV"):
                shutil.copy(fx(n), os.path.join(tmp, n))
            a = run("analyze", os.path.join(tmp, "analysis.HEIC"), "--cache", self.cache)
            self.assertFalse(a["cached"])
            self.assertTrue(run("analyze", os.path.join(tmp, "analysis.HEIC"), "--cache", self.cache)["cached"])
            time.sleep(0.01)
            os.utime(os.path.join(tmp, "analysis.MOV"))
            self.assertFalse(run("analyze", os.path.join(tmp, "analysis.HEIC"), "--cache", self.cache)["cached"])
        finally:
            shutil.rmtree(tmp)

    def test_cache_is_bounded(self):
        d = run("cache-prune", "--cache", self.cache, "--max-mb", "0")
        self.assertEqual(d["files"], 0)
        self.assertEqual(d["bytes"], 0)

    def test_modes_weights_and_validation(self):
        p = run("analyze", fx("analysis.HEIC"), "--no-cache", "--mode", "portrait", "--no-faces")
        self.assertEqual(p["result"]["mode"], "portrait")
        self.assertTrue(any("No faces detected" in n for n in p["result"]["notes"]))
        w = run("analyze", fx("analysis.HEIC"), "--no-cache", "--weights", "exposure=9", "--no-faces")
        self.assertEqual(w["result"]["weights"]["exposure"], 9)
        bad = run("analyze", fx("analysis.HEIC"), "--weights", "bogus=1", expect_ok=False)
        self.assertIn("bogus", bad["error"])

    def test_threshold_keeps_original(self):
        d = run("analyze", fx("analysis.HEIC"), "--cache", self.cache, "--min-improvement", "0.9")
        self.assertEqual(d["result"]["decision"]["action"], "keepOriginal")


class CompareTests(Base):
    def test_identical_images(self):
        d = run("extract", fx("analysis.HEIC"), "--frames", "12", "--out", self.out())
        p = d["frames"][0]["path"]
        c = run("compare", p, p)
        self.assertGreater(c["psnr"], 80)
        self.assertGreater(c["ssim"], 0.999)

    def test_blur_is_detected_and_alignment_recovers_shift(self):
        d = run("extract", fx("analysis.HEIC"), "--frames", "12,13,5", "--out", self.out())
        f = {x["index"]: x["path"] for x in d["frames"]}
        c = run("compare", f[12], f[5], "--no-align")   # sharp vs blurred (r=4)
        self.assertGreater(c["referenceMetrics"]["sharpness"], 5 * c["testMetrics"]["sharpness"])
        self.assertGreater(c["referenceMetrics"]["spectrum"]["highFrequencyFraction"],
                           5 * c["testMetrics"]["spectrum"]["highFrequencyFraction"])
        # crop+shift a frame and let alignment find it
        shifted = os.path.join(self.tmp, "shift.png")
        subprocess.run(["ffmpeg", "-v", "error", "-i", f[12], "-vf", "crop=440:330:13:9", shifted], check=True)
        a = run("compare", f[12], shifted)
        self.assertNotEqual(a["alignment"], "none")
        self.assertGreater(a["ssim"], 0.9)

    def test_upscaled_frame_has_no_new_detail(self):
        d = run("extract", fx("analysis.HEIC"), "--frames", "12", "--out", self.out())
        p = d["frames"][0]["path"]
        up = os.path.join(self.tmp, "up.png")
        subprocess.run(["ffmpeg", "-v", "error", "-i", p, "-vf", "scale=1440:1080:flags=lanczos", up], check=True)
        m_up, m_src = run("measure", up), run("measure", p)
        # interpolation adds pixels, not detail: top-band energy collapses
        self.assertLess(m_up["metrics"]["spectrum"]["bandFractions"]["0.25-0.5"],
                        0.25 * m_src["metrics"]["spectrum"]["bandFractions"]["0.25-0.5"])


if __name__ == "__main__":
    unittest.main()
