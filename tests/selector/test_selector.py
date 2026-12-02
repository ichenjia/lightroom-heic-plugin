"""LiveKeySelector protocol tests (headless mode of the real app binary)."""
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest

SELECTOR = os.environ["SELECTOR"]
FIX = os.environ["FIXTURES"]


class Session:
    def __init__(self, names, **kw):
        self.dir = tempfile.mkdtemp(prefix="lks-test-")
        self.lib = os.path.join(self.dir, "lib")
        os.makedirs(self.lib)
        for n in os.listdir(FIX):
            if n.endswith((".HEIC", ".MOV", ".JPG")):
                shutil.copy(os.path.join(FIX, n), self.lib)
        self.events = os.path.join(self.dir, "events.jsonl")
        self.state = os.path.join(self.dir, "state.json")
        self.data = {"protocolVersion": 1, "sessionId": kw.pop("sid", "s1"),
                     "photos": [{"id": f"p{i}", "path": os.path.join(self.lib, n)} for i, n in enumerate(names)],
                     "eventsPath": self.events, "statePath": self.state, "cacheDir": os.path.join(self.dir, "cache")}
        self.data.update(kw)
        self.path = os.path.join(self.dir, "session.json")
        self.write()

    def write(self):
        json.dump(self.data, open(self.path, "w"))

    def run(self, script, extra=()):
        sp = os.path.join(self.dir, "script.json")
        json.dump(script, open(sp, "w"))
        p = subprocess.run(["/usr/bin/time", "-l", SELECTOR, "--session", self.path, "--script", sp, *extra],
                           capture_output=True, text=True, timeout=600)
        m = re.search(r"(\d+)\s+maximum resident set size", p.stderr)
        self.peak_mb = int(m.group(1)) / 1048576 if m else None
        return p.returncode

    def read_events(self):
        if not os.path.exists(self.events):
            return []
        return [json.loads(l) for l in open(self.events)]

    def read_state(self):
        return json.load(open(self.state))

    def cleanup(self):
        shutil.rmtree(self.dir, ignore_errors=True)


class ProtocolTests(unittest.TestCase):
    def setUp(self):
        self.s = None

    def tearDown(self):
        if self.s:
            self.s.cleanup()

    def test_event_log_structure(self):
        self.s = Session(["live.HEIC", "analysis.HEIC"])
        self.assertEqual(self.s.run({"default": "best"}), 0)
        ev = self.s.read_events()
        self.assertEqual(ev[0]["type"], "ready")
        self.assertIsInstance(ev[0]["pid"], int)
        self.assertEqual(ev[0]["protocol"], 1)
        self.assertEqual(ev[-1]["type"], "finished")
        self.assertEqual(ev[-1]["reason"], "completed")
        self.assertEqual([e["seq"] for e in ev], list(range(1, len(ev) + 1)))
        for line in open(self.s.events):
            self.assertTrue(line.endswith("\n"))
            json.loads(line)

    def test_selected_event_contents_and_state(self):
        self.s = Session(["live.HEIC"])
        self.s.run({"photos": {"live.HEIC": {"action": "frames", "frames": [30, 3]}}})
        sel = [e for e in self.s.read_events() if e["type"] == "selected"][0]
        self.assertEqual(sel["photoId"], "p0")
        self.assertEqual([f["index"] for f in sel["frames"]], [3, 30])
        for f in sel["frames"]:
            self.assertTrue(os.path.exists(f["path"]))
            self.assertEqual(os.path.dirname(f["path"]), self.s.lib)          # next to the original by default
            self.assertRegex(os.path.basename(f["path"]), r"^live_LIVE_F00(03|30)\.tif$")
            self.assertEqual(f["bitsPerComponent"], 16)
            self.assertEqual(f["inheritedExposure"], "1/100 s, ISO 100")
        self.assertEqual((sel["stillWidth"], sel["stillHeight"]), (640, 480))
        st = self.s.read_state()
        self.assertEqual(st["decisions"][self.s.data["photos"][0]["path"]], {"status": "selected", "frames": [3, 30],
                                                                              "paths": [f["path"] for f in sel["frames"]]})

    def test_original_and_skip_write_no_files(self):
        self.s = Session(["live.HEIC", "analysis.HEIC"])
        before = set(os.listdir(self.s.lib))
        self.s.run({"photos": {"live.HEIC": {"action": "original"}, "analysis.HEIC": {"action": "skip"}}})
        types = [e["type"] for e in self.s.read_events()]
        self.assertIn("keptOriginal", types)
        self.assertIn("skipped", types)
        self.assertEqual(set(os.listdir(self.s.lib)), before)

    def test_key_frame_among_selection_is_not_duplicated(self):
        self.s = Session(["live.HEIC"])
        self.s.run({"photos": {"live.HEIC": {"action": "frames", "frames": [21, 22]}}})
        sel = [e for e in self.s.read_events() if e["type"] == "selected"][0]
        self.assertEqual([f["index"] for f in sel["frames"]], [22])

    def test_resume_after_cancel(self):
        self.s = Session(["live.HEIC", "analysis.HEIC", "renamed.HEIC"])
        self.s.run({"default": "best", "stopAfter": 1})
        ev = self.s.read_events()
        self.assertEqual(ev[-1]["reason"], "cancelled")
        first_seq = ev[-1]["seq"]
        decided = len(self.s.read_state()["decisions"])
        self.assertEqual(decided, 1)
        self.s.run({"default": "best"})
        ev2 = self.s.read_events()[len(ev):]
        self.assertEqual(ev2[0]["type"], "ready")
        self.assertEqual(ev2[0]["resumedDecisions"], 1)
        self.assertGreater(ev2[0]["seq"], first_seq)                 # numbering continues
        done = [e["photoId"] for e in ev2 if e["type"] in ("selected", "keptOriginal")]
        self.assertEqual(sorted(done), ["p1", "p2"])                 # p0 not redone
        self.assertEqual(ev2[-1]["reason"], "completed")

    def test_errors_are_events(self):
        self.s = Session(["plain.HEIC", "corrupt.HEIC", "missing.HEIC", "live.HEIC"])
        self.s.run({"photos": {"live.HEIC": {"action": "frames", "frames": [999]}}})
        errs = {e["photoId"]: e["message"] for e in self.s.read_events() if e["type"] == "error"}
        self.assertIn("no Live Photo video found", errs["p0"])
        self.assertIn("damaged or incomplete", errs["p1"])
        self.assertIn("cannot read image", errs["p2"])
        self.assertIn("out of range", errs["p3"])

    def test_custom_destination_and_format(self):
        dest = tempfile.mkdtemp()
        try:
            self.s = Session(["analysis.HEIC"], output={"format": "heic", "dynamicRange": "sdr", "destination": dest})
            self.s.run({"default": "best"})
            sel = [e for e in self.s.read_events() if e["type"] == "selected"][0]
            self.assertEqual(os.path.dirname(sel["frames"][0]["path"]), dest)
            self.assertTrue(sel["frames"][0]["path"].endswith("_LIVE_F0039.heic"))
            self.assertEqual(sel["recommendation"]["rank"], 1)
            self.assertTrue(any("Less blur" in r for r in sel["recommendation"]["reasons"]))
        finally:
            shutil.rmtree(dest)

    def test_automatic_decisions(self):
        self.s = Session(["analysis.HEIC", "vfr.HEIC", "live.HEIC"], scoring={"minImprovement": 0.08})
        self.s.run({"default": "auto"})
        by = {e["photoId"]: e["type"] for e in self.s.read_events() if "photoId" in e and e["type"] != "progress"}
        self.assertEqual(by["p0"], "selected")       # clear improvement
        self.assertEqual(by["p1"], "needsReview")    # borderline
        self.assertIn(by["p2"], ("keptOriginal", "needsReview", "selected"))

    def test_never_writes_inside_packages(self):
        self.s = Session([])
        pkg = os.path.join(self.s.lib, "IMG_9001.pvt")
        shutil.copytree(os.path.join(FIX, "IMG_9001.pvt"), pkg)
        before = sorted(os.listdir(pkg))
        self.s.data["photos"] = [{"id": "p0", "path": os.path.join(pkg, "IMG_9001.HEIC")}]
        self.s.write()
        self.s.run({"photos": {"IMG_9001.HEIC": {"action": "frames", "frames": [5]}}})
        sel = [e for e in self.s.read_events() if e["type"] == "selected"][0]
        self.assertEqual(os.path.dirname(sel["frames"][0]["path"]), self.s.lib)
        self.assertEqual(sorted(os.listdir(pkg)), before)

    def test_rejects_wrong_protocol_version(self):
        self.s = Session(["live.HEIC"], protocolVersion=99)
        self.assertEqual(self.s.run({}), 2)

    def test_minimal_session_uses_defaults(self):
        self.s = Session(["live.HEIC"])
        for k in ("cacheDir",):
            self.s.data.pop(k)
        self.s.write()
        self.assertEqual(self.s.run({"default": "original"}), 0)

    def test_memory_is_bounded_by_window_not_batch(self):
        small = Session(["analysis.HEIC"] * 4, sid="small")
        large = Session(["analysis.HEIC"] * 24, sid="large")
        try:
            # distinct paths so nothing is served from the cache
            for s, n in ((small, 4), (large, 24)):
                photos = []
                for i in range(n):
                    for ext in ("HEIC", "MOV"):
                        os.link(os.path.join(s.lib, f"analysis.{ext}"), os.path.join(s.lib, f"a{i:03d}.{ext}"))
                    photos.append({"id": f"p{i}", "path": os.path.join(s.lib, f"a{i:03d}.HEIC")})
                s.data["photos"] = photos
                s.write()
                self.assertEqual(s.run({"default": "original"}), 0)
            self.assertLess(large.peak_mb, small.peak_mb * 1.35, (small.peak_mb, large.peak_mb))
            self.assertLess(large.peak_mb, 400)
        finally:
            small.cleanup()
            large.cleanup()


if __name__ == "__main__":
    unittest.main()
