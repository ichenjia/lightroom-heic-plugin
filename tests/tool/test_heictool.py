"""Integration tests for the heictool binary against generated fixtures.

Pixel checks decode output with ffmpeg so they don't trust ImageIO to grade
its own homework.
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest

TOOL = os.environ["HEICTOOL"]
FIX = os.environ["FIXTURES"]
META = json.load(open(os.path.join(FIX, "meta.json")))


def run(*args, expect_ok=True):
    p = subprocess.run([TOOL, *args], capture_output=True, text=True, timeout=120)
    out = json.loads(p.stdout)
    if expect_ok:
        assert p.returncode == 0 and out["ok"], f"{args}: {p.stdout} {p.stderr}"
    return out


def fx(name):
    return os.path.join(FIX, name)


def rgb(path):
    """Decode an image to (width, height, bytes) with ffmpeg."""
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                            "stream=width,height", "-of", "json", path], capture_output=True, text=True)
    s = json.loads(probe.stdout)["streams"][0]
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                         capture_output=True).stdout
    return s["width"], s["height"], raw


def pixel(img, x, y):
    w, _, raw = img
    i = (y * w + x) * 3
    return tuple(raw[i:i + 3])


def frame_number(img):
    """Read the fixture's 6-bit frame index. Stored block b sits at x=64+32b..88+32b,
    y=100..140; after the 90° clockwise display rotation its centre is (119, 76+32b)."""
    return sum(1 << b for b in range(6) if sum(pixel(img, 119, 76 + 32 * b)) > 3 * 128)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="heictool-test-")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)


class InfoTests(Base):
    def test_live_photo_info(self):
        d = run("info", fx("live.HEIC"))
        self.assertEqual(d["uti"], "public.heic")
        self.assertEqual((d["width"], d["height"]), tuple(META["photoSize"]))
        self.assertEqual(d["contentIdentifier"], META["liveCID"])
        self.assertEqual(d["exif"]["DateTimeOriginal"], "2025:06:01 12:00:00")
        self.assertEqual(d["tiff"]["Model"], "iPhone 16 Pro")
        self.assertAlmostEqual(d["makerApple"]["33"], 1.25)
        self.assertEqual({a["type"] for a in d["auxiliary"]},
                         {"disparity", "portraitMatte", "skinMatte", "skyMatte", "hdrGainMap"})

    def test_live_video_pairing_and_movie_metadata(self):
        d = run("info", fx("live.HEIC"))
        self.assertEqual(d["livePairing"], "basename+contentIdentifier")
        v = d["liveVideo"]
        self.assertEqual(os.path.basename(v["path"]), "live.MOV")
        self.assertEqual(v["contentIdentifier"], META["liveCID"])
        self.assertAlmostEqual(v["stillImageTime"], META["stillTime"], places=3)
        self.assertEqual(v["frameRate"], META["fps"])
        self.assertEqual(v["estimatedFrameCount"], META["frameCount"])
        # stored 320x240, rotated 90° for display
        self.assertEqual((v["width"], v["height"]), (240, 320))

    def test_pairing_by_content_identifier_when_renamed(self):
        d = run("info", fx("renamed.HEIC"))
        self.assertEqual(d["livePairing"], "contentIdentifier")
        self.assertEqual(os.path.basename(d["liveVideo"]["path"]), "clip_0042.MOV")

    def test_no_scan_disables_content_identifier_search(self):
        self.assertNotIn("liveVideo", run("info", fx("renamed.HEIC"), "--no-scan"))

    def test_same_name_different_capture_is_rejected(self):
        self.assertNotIn("liveVideo", run("info", fx("mismatch.HEIC")))

    def test_most_compatible_jpeg_pairs_by_name(self):
        d = run("info", fx("compat.JPG"))
        self.assertEqual(d["livePairing"], "basename")
        self.assertNotIn("stillImageTime", d["liveVideo"])

    def test_plain_heic(self):
        d = run("info", fx("plain.HEIC"))
        self.assertEqual(d["auxiliary"], [])
        self.assertNotIn("liveVideo", d)
        self.assertNotIn("makerApple", d)

    def test_burst_image_count(self):
        self.assertEqual(run("info", fx("burst.HEIC"))["imageCount"], 3)

    def test_errors_are_json(self):
        d = run("info", "/does/not/exist.heic", expect_ok=False)
        self.assertFalse(d["ok"])
        self.assertIn("file not found", d["error"])
        self.assertFalse(run("bogus", expect_ok=False)["ok"])
        self.assertIn("--out", run("frames", fx("live.MOV"), expect_ok=False)["error"])
        self.assertIn("unknown format", run("frames", fx("live.MOV"), "--out", self.tmp, "--format", "gif",
                                            expect_ok=False)["error"])


class FrameTests(Base):
    def frames(self, *extra):
        return run("frames", fx("live.MOV"), "--out", self.tmp, "--still", fx("live.HEIC"), *extra)

    def test_extracts_all_frames_with_single_key_photo(self):
        d = self.frames()
        self.assertEqual(d["decodedFrames"], META["frameCount"])
        self.assertEqual([f["index"] for f in d["frames"]], list(range(META["frameCount"])))
        keys = [f["index"] for f in d["frames"] if f["isKey"]]
        self.assertEqual(keys, [META["stillFrame"]])
        for f in d["frames"]:
            self.assertTrue(os.path.exists(f["path"]))

    def test_frames_contain_the_right_video_frame(self):
        d = self.frames("--every", "7")
        indices = [f["index"] for f in d["frames"]]
        self.assertEqual(indices, [0, 7, 14, 21, 28, 35, 42])  # 21 is on stride and the key photo
        for f in d["frames"]:
            self.assertEqual(frame_number(rgb(f["path"])), f["index"])

    def test_frame_decoder_agrees_with_ffmpeg(self):
        # sanity-check the binary-block reader on ffmpeg's own decode of the MOV
        for n in (0, 13, 44):
            ref = os.path.join(self.tmp, f"ref{n}.png")
            subprocess.run(["ffmpeg", "-v", "error", "-i", fx("live.MOV"), "-vf", f"select=eq(n\\,{n})",
                            "-frames:v", "1", ref], check=True)
            self.assertEqual(frame_number(rgb(ref)), n)

    def test_key_photo_is_always_included(self):
        d = self.frames("--every", "10")
        self.assertEqual([f["index"] for f in d["frames"]], [0, 10, 20, 21, 30, 40])

    def test_max_caps_regular_frames(self):
        d = self.frames("--max", "2")
        self.assertEqual([f["index"] for f in d["frames"]], [0, 1, 21])

    def test_rotation_matches_ffmpeg_autorotate(self):
        f = self.frames("--max", "1")["frames"][0]
        ours = rgb(f["path"])
        self.assertEqual(ours[:2], (240, 320))
        # The marker is painted in the stored top-left; a 90° clockwise display
        # rotation moves it to the top-right.
        self.assertGreater(pixel(ours, 235, 5)[0], 200)
        self.assertLess(pixel(ours, 5, 5)[0], 100)
        ref = os.path.join(self.tmp, "ref.png")
        subprocess.run(["ffmpeg", "-v", "error", "-i", fx("live.MOV"), "-frames:v", "1", ref], check=True)
        theirs = rgb(ref)
        self.assertEqual(theirs[:2], ours[:2])
        for x, y in [(5, 5), (235, 5), (5, 315), (235, 315)]:
            self.assertEqual(pixel(ours, x, y)[0] > 128, pixel(theirs, x, y)[0] > 128, (x, y))

    def test_capture_time_is_shifted_per_frame(self):
        d = self.frames("--every", "15")
        by_index = {f["index"]: f for f in d["frames"]}
        # still: 12:00:00.500 at t=0.7s
        expect = {0: ("2025:06:01 11:59:59", "800"), 21: ("2025:06:01 12:00:00", "500"),
                  30: ("2025:06:01 12:00:00", "800")}
        for i, (date, sub) in expect.items():
            exif = run("info", by_index[i]["path"], "--no-scan")["exif"]
            self.assertEqual(exif["DateTimeOriginal"], date, i)
            self.assertEqual(exif["SubsecTimeOriginal"], sub, i)
            self.assertEqual(exif["OffsetTimeOriginal"], "+02:00")

    def test_frames_inherit_camera_and_gps_but_not_makernote(self):
        f = self.frames("--max", "1")["frames"][0]
        d = run("info", f["path"], "--no-scan")
        self.assertEqual(d["tiff"]["Model"], "iPhone 16 Pro")
        self.assertEqual(d["tiff"]["Orientation"], 1)
        self.assertAlmostEqual(d["gps"]["Latitude"], 37.7749, places=3)
        self.assertNotIn("makerApple", d)
        self.assertIn("Live Photo frame 0", d["exif"]["UserComment"])

    def test_formats(self):
        for fmt, uti, depth in [("jpeg", "public.jpeg", 8), ("heic", "public.heic", 8),
                                ("tiff", "public.tiff", 8), ("tiff16", "public.tiff", 16)]:
            out = os.path.join(self.tmp, fmt)
            f = run("frames", fx("live.MOV"), "--out", out, "--format", fmt, "--max", "1")["frames"][0]
            d = run("info", f["path"], "--no-scan")
            self.assertEqual(d["uti"], uti, fmt)
            self.assertEqual(d["bitDepth"], depth, fmt)

    def test_existing_files_are_kept_unless_overwrite(self):
        first = self.frames("--max", "1")["frames"][0]
        os.utime(first["path"], (0, 0))
        again = self.frames("--max", "1")["frames"][0]
        self.assertTrue(again.get("existing"))
        self.assertEqual(os.stat(first["path"]).st_mtime, 0)
        self.frames("--max", "1", "--overwrite")
        self.assertNotEqual(os.stat(first["path"]).st_mtime, 0)

    def test_video_without_still_time_uses_midpoint(self):
        d = run("frames", fx("compat.MOV"), "--out", self.tmp, "--every", "100")
        self.assertNotIn("stillImageTime", d)
        # target is the midpoint (0.75 s); keyTime is the nearest real frame's timestamp
        self.assertAlmostEqual(d["keyTime"], 22 / 30, places=4)
        self.assertEqual([f["index"] for f in d["frames"] if f["isKey"]], [22])


class LayerAndImageTests(Base):
    def test_layers(self):
        d = run("layers", fx("live.HEIC"), "--out", self.tmp)
        layers = {l["type"]: l for l in d["layers"]}
        self.assertEqual(set(layers), {"disparity", "portraitMatte", "skinMatte", "skyMatte", "hdrGainMap"})
        disp = layers["disparity"]
        self.assertAlmostEqual(disp["min"], 0.2, places=2)
        self.assertAlmostEqual(disp["max"], 1.8, places=2)
        for l in layers.values():
            self.assertEqual((l["width"], l["height"]), tuple(META["photoSize"]))
            info = run("info", l["path"], "--no-scan")
            self.assertEqual(info["bitDepth"], 16)
        # disparity ramps left→right and is normalised to the full range
        img = rgb(disp["path"])
        self.assertLess(pixel(img, 2, 240)[0], 30)
        self.assertGreater(pixel(img, 637, 240)[0], 225)
        # sky matte: white top half (Core Image y-up → image top)
        sky = rgb(layers["skyMatte"]["path"])
        self.assertGreater(pixel(sky, 320, 50)[0], 200)
        self.assertLess(pixel(sky, 320, 430)[0], 50)

    def test_layers_native_size(self):
        d = run("layers", fx("live.HEIC"), "--out", self.tmp, "--no-match-size")
        self.assertTrue(all((l["width"], l["height"]) == (320, 240) for l in d["layers"]))

    def test_plain_has_no_layers(self):
        self.assertEqual(run("layers", fx("plain.HEIC"), "--out", self.tmp)["layers"], [])

    def test_burst_images(self):
        d = run("images", fx("burst.HEIC"), "--out", self.tmp)
        self.assertEqual([i["index"] for i in d["images"]], [0, 1, 2])
        self.assertEqual([i["isKey"] for i in d["images"]], [True, False, False])
        reds = [pixel(rgb(i["path"]), 100, 75)[0] for i in d["images"]]
        self.assertTrue(reds[0] < reds[1] < reds[2], reds)


if __name__ == "__main__":
    unittest.main()
