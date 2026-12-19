"""Tests of tools/browser_demo/demo.py and of page/timeline.js, which computes each number that
the recording shows (tools/scripts_test.sh). The tests of timeline.js run it with node, and skip
where no node is on the path."""

import json
import os
import pathlib
import shutil
import subprocess
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import demo

TIMELINE = pathlib.Path(__file__).parent / "page" / "timeline.js"
# Prints what timeline.js gives for the session of the first argument: each point, and the frame
# once the second argument's count of points is known.
SCRIPT = """
const timeline = await import(process.argv[1]);
const session = JSON.parse(process.argv[2]);
const all = timeline.points(session);
const shown = Number(process.argv[3]);
// JSON has no NaN: it stays in the output as a text, so that a test does not read it as null.
const text = (key, value) => (typeof value === "number" && !Number.isFinite(value) ? String(value) : value);
console.log(JSON.stringify({ all, frame: timeline.frame(session, all, shown, shown === all.length) }, text));
"""
SAMPLE_MS = 250


def samples(stage, counts, network=True, server=0.2):
    """A stage's samples: one each 250 ms, the first at 0, with the server at `server` of a core."""
    result = []
    for index, received in enumerate(counts):
        taken = {"stage": stage, "ms": index * SAMPLE_MS, "received": received}
        taken["wall_s"] = 10 + stage + index * 0.25
        taken["server_s"] = 1 + index * 0.25 * server
        if network:
            taken["network_s"] = 2 + index * 0.25
        result.append(taken)
    return result


def session():
    """Three stages: two calls of 1,024-byte messages over 1.5 s, then twice one call for 0.25 s."""
    first = [[0, 0], [250, 250], [500, 500], [750, 750], [1000, 1000], [2000, 2000], [3000, 3000]]
    stages = [{"bytes": 1024, "seconds": 1.5}, {"bytes": 64, "seconds": 0.25}, {"bytes": 64, "seconds": 0.25}]
    taken = samples(0, first) + samples(1, [[0], [100]], network=False) + samples(2, [[0], [50]], server=0.4)
    timing = {"lead_s": 1.5, "hold_s": 7.0}
    return {"meta": {}, "timing": timing, "sample_ms": SAMPLE_MS, "stages": stages, "samples": taken}


def timeline(shown):
    command = ["node", "--input-type=module", "-e", SCRIPT, TIMELINE.as_uri(), json.dumps(session()), str(shown)]
    return json.loads(subprocess.run(command, check=True, capture_output=True, text=True).stdout)


@unittest.skipUnless(shutil.which("node"), "no node on the path")
class TimelineTest(unittest.TestCase):
    def test_a_point_counts_the_last_second_and_the_run(self):
        points = timeline(0)["all"]
        self.assertEqual(8, len(points))
        # The first point has one interval behind it: 500 echoes in 250 ms.
        self.assertAlmostEqual(2000, points[0]["rate"])
        # The fifth has five, and counts the last four: 3,500 echoes in one second.
        self.assertAlmostEqual(3500, points[4]["rate"])
        self.assertAlmostEqual(5000, points[5]["rate"])
        self.assertAlmostEqual(5000 * 1024 / (1024 * 1024), points[5]["mib"])
        self.assertEqual(6000, points[5]["echoes"])
        # A stage's echoes follow those of each stage before it in the run's count.
        self.assertAlmostEqual(400, points[6]["rate"])
        self.assertEqual(6100, points[6]["echoes"])
        self.assertEqual(6150, points[7]["echoes"])

    def test_a_share_is_cpu_seconds_over_the_clock(self):
        points = timeline(0)["all"]
        self.assertAlmostEqual(0.2, points[5]["server"])
        self.assertAlmostEqual(1.0, points[5]["network"])
        # The recorder took no reading of the network process in the second stage.
        self.assertAlmostEqual(0.2, points[6]["server"])
        self.assertIsNone(points[6]["network"])

    def test_the_summary_is_each_stage_echoes_over_its_time(self):
        frame = timeline(8)["frame"]
        self.assertTrue(frame["done"])
        first, second, _ = frame["summary"]
        self.assertAlmostEqual(4000, first["rate"])
        self.assertAlmostEqual(4000 * 1024 / (1024 * 1024), first["mib"])
        self.assertAlmostEqual(0.2, first["server"])
        self.assertAlmostEqual(1.0, first["network"])
        self.assertAlmostEqual(400, second["rate"])
        self.assertIsNone(second["network"])
        self.assertAlmostEqual(4000, frame["best"]["rate"])
        self.assertAlmostEqual(4000 * 1024 / (1024 * 1024), frame["best"]["mib"])
        # The shares beside them are those of the stage of the most messages a second.
        self.assertAlmostEqual(0.2, frame["best"]["server"])
        self.assertAlmostEqual(1.0, frame["best"]["network"])

    def test_a_frame_shows_the_points_so_far(self):
        frame = timeline(5)["frame"]
        self.assertFalse(frame["done"])
        self.assertEqual(5, len(frame["points"]))
        self.assertAlmostEqual(3500, frame["last"]["rate"])
        # The first stage held 4,000 echoes in its first 1.25 s.
        self.assertAlmostEqual(3200, frame["summary"][0]["rate"])
        self.assertIsNone(frame["summary"][1]["rate"])
        self.assertEqual(0, timeline(0)["frame"]["last"]["echoes"])


# Whether this system gives each process's parent and CPU time as files, as Linux does.
PROC = pathlib.Path("/proc/self/stat").exists()


class DemoTest(unittest.TestCase):
    def test_the_duration_gives_each_point_one_interval(self):
        # Eight samples follow another of their stage: 1.5 s, 8 intervals of 0.25 s, and 7 s.
        self.assertEqual(10.5, demo.duration(session()))

    def test_the_composition_holds_each_part(self):
        work = pathlib.Path(self.enterContext(demo.tempfile.TemporaryDirectory()))
        (work / "view.css").write_text("body { color: red; }")
        (work / "composition.js").write_text('document.title = "</script>";')
        run = session()
        run["meta"] = {"page": "</script><b>"}
        page = demo.composition(run, work)
        self.assertNotIn("__", page)
        self.assertIn('data-duration="10.5"', page)
        self.assertIn("body { color: red; }", page)
        # A text of the session or of the script does not end the element that holds it.
        self.assertEqual(2, page.count("</script>"))
        self.assertIn('"page": "<\\/script><b>"', page)

    @unittest.skipUnless(PROC, "no /proc")
    def test_a_process_is_started_by_its_parent(self):
        self.assertTrue(demo.started_by(os.getpid(), os.getppid()))
        self.assertTrue(demo.started_by(os.getpid(), os.getpid()))
        self.assertFalse(demo.started_by(os.getppid(), os.getpid()))

    @unittest.skipUnless(PROC, "no /proc")
    def test_cpu_seconds_grow(self):
        before = demo.cpu_seconds(os.getpid())
        while demo.cpu_seconds(os.getpid()) == before:
            sum(range(100000))
        self.assertGreater(demo.cpu_seconds(os.getpid()), before)

    @unittest.skipUnless(PROC, "no /proc")
    def test_the_machine_names_its_cores(self):
        self.assertIn(f"{os.cpu_count()} cores", demo.machine())


if __name__ == "__main__":
    unittest.main()
