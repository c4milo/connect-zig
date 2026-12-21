"""Tests of tools/browser_demo/demo.py and of page/timeline.js, which computes each number that
the recording shows (tools/scripts_test.sh). The tests of timeline.js run it with node, and skip
where no node is on the path."""

import http.server
import json
import os
import pathlib
import shutil
import subprocess
import sys
import threading
import unittest
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import demo

TIMELINE = pathlib.Path(__file__).parent / "page" / "timeline.js"
LATENCY_JS = pathlib.Path(__file__).parent / "page" / "latency.js"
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
# Prints what latency.js gives: the bucket of each time of the first argument, in milliseconds,
# the time of each bucket of the second, and the p50 and the p99 of the histogram of the third.
LATENCY_SCRIPT = """
const latency = await import(process.argv[1]);
const [times, buckets, counts] = process.argv.slice(2).map((argument) => JSON.parse(argument));
const histogram = latency.empty();
for (const [bucket, count] of counts) histogram[bucket] = count;
console.log(JSON.stringify({
  buckets: times.map(latency.bucketOf),
  times: buckets.map(latency.timeOf),
  p50: latency.percentile(histogram, 0.5),
  p99: latency.percentile(histogram, 0.99),
}));
"""
SAMPLE_MS = 250
BUCKETS = 145


def time_of(bucket):
    """The time of a bucket of page/latency.js in milliseconds: the upper bound, 4 µs times 2^(b/8)."""
    return 4 * 2 ** (min(bucket, BUCKETS - 2) / 8) / 1000


def histogram(counts):
    """A histogram of page/latency.js with `counts[bucket]` times in each bucket it names."""
    result = [0] * BUCKETS
    for bucket, count in counts.items():
        result[bucket] = count
    return result


# Each stage's histograms, one for each sample, of the echoes so far. In the first stage the
# echoes of the first second take bucket 30, and those after it buckets 60 and 100.
LATENCY = [
    [{}, {30: 500}, {30: 1000}, {30: 1500}, {30: 2000}, {30: 2000, 60: 1900, 100: 100}, {30: 2000, 60: 3800, 100: 200}],
    [{}, {10: 98, 40: 2}],
    [{}, {20: 50}],
]


def samples(stage, counts, network=True, server=0.2):
    """A stage's samples: one each 250 ms, the first at 0, with the server at `server` of a core."""
    result = []
    for index, received in enumerate(counts):
        taken = {"stage": stage, "ms": index * SAMPLE_MS, "received": received}
        taken["latency"] = histogram(LATENCY[stage][index])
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


def node(script, *arguments):
    command = ["node", "--input-type=module", "-e", script, *arguments]
    return json.loads(subprocess.run(command, check=True, capture_output=True, text=True).stdout)


def timeline(shown, run=None):
    return node(SCRIPT, TIMELINE.as_uri(), json.dumps(run or session()), str(shown))


def latency(times, buckets, counts):
    return node(LATENCY_SCRIPT, LATENCY_JS.as_uri(), *map(json.dumps, [times, buckets, list(counts.items())]))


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

    def test_a_point_times_the_echoes_of_the_last_second(self):
        points = timeline(0)["all"]
        # The fourth point's second holds 2,000 echoes in bucket 30.
        self.assertAlmostEqual(time_of(30), points[3]["p50"])
        self.assertAlmostEqual(time_of(30), points[3]["p99"])
        # The fifth's holds 1,500 in bucket 30, 1,900 in bucket 60, and 100 in bucket 100: the
        # 1,750th time is in bucket 60, and the 3,465th in bucket 100.
        self.assertAlmostEqual(time_of(60), points[4]["p50"])
        self.assertAlmostEqual(time_of(100), points[4]["p99"])
        self.assertAlmostEqual(time_of(10), points[6]["p50"])
        self.assertAlmostEqual(time_of(40), points[6]["p99"])

    def test_the_summary_times_each_stage_and_keeps_the_least(self):
        frame = timeline(8)["frame"]
        first, second, third = frame["summary"]
        # The first stage's 6,000 echoes: 2,000 in bucket 30, 3,800 in 60, and 200 in 100.
        self.assertAlmostEqual(time_of(60), first["p50"])
        self.assertAlmostEqual(time_of(100), first["p99"])
        self.assertAlmostEqual(time_of(40), second["p99"])
        self.assertAlmostEqual(time_of(20), third["p99"])
        # Each time at the end is the least that a stage held, whichever stage held it.
        self.assertAlmostEqual(time_of(10), frame["best"]["p50"])
        self.assertAlmostEqual(time_of(20), frame["best"]["p99"])
        # The table does not hold a time of a stage that has no point yet.
        self.assertIsNone(timeline(5)["frame"]["summary"][2]["p50"])

    def test_a_session_with_no_times_shows_none(self):
        run = session()
        for sample in run["samples"]:
            del sample["latency"]
        frame = timeline(8, run)["frame"]
        self.assertIsNone(frame["points"][4]["p50"])
        self.assertIsNone(frame["summary"][0]["p99"])
        self.assertIsNone(frame["best"]["p50"])
        self.assertAlmostEqual(4000, frame["best"]["rate"])


@unittest.skipUnless(shutil.which("node"), "no node on the path")
class LatencyTest(unittest.TestCase):
    def test_a_time_takes_the_bucket_whose_bound_is_above_it(self):
        step = 2 ** (1 / 8)
        # The last bucket starts at 4 µs times 2^(143/8): 961.68 ms.
        times = [0, 0.0039, 0.004, 0.004 * step * 0.999, 0.004 * step, 0.008, 0.1, 1, 961, 962, 10000]
        result = latency(times, [], {})
        self.assertEqual([0, 0, 1, 1, 2, 9, 38, 64, 143, 144, 144], result["buckets"])

    def test_a_bucket_stands_for_its_upper_bound(self):
        result = latency([0.1, 2.5], [0, 1, 9, 143, 144], {})
        self.assertEqual([time_of(bucket) for bucket in [0, 1, 9, 143, 143]], result["times"])
        # A time is at most one bucket, 9%, under the time that stands for it.
        for time, bucket in zip([0.1, 2.5], result["buckets"], strict=True):
            self.assertLessEqual(time, time_of(bucket))
            self.assertGreater(time * 2 ** (1 / 8), time_of(bucket))

    def test_a_percentile_is_the_bucket_of_its_rank(self):
        # 100 times: the 50th is in bucket 5, and the 99th in bucket 7.
        result = latency([], [], {5: 50, 6: 48, 7: 1, 8: 1})
        self.assertAlmostEqual(time_of(5), result["p50"])
        self.assertAlmostEqual(time_of(7), result["p99"])
        # 3 times: the rank of the p50 is 1.5, which rounds up to the 2nd time, and that of the
        # p99 is 2.97, the 3rd time.
        result = latency([], [], {5: 1, 6: 1, 7: 1})
        self.assertAlmostEqual(time_of(6), result["p50"])
        self.assertAlmostEqual(time_of(7), result["p99"])
        self.assertIsNone(latency([], [], {})["p50"])


# Whether this system gives each process's parent and CPU time as files, as Linux does.
PROC = pathlib.Path("/proc/self/stat").exists()


class DemoTest(unittest.TestCase):
    def test_the_duration_gives_each_point_one_interval(self):
        # Eight samples follow another of their stage: 1.5 s, 8 intervals of 0.25 s, and 7 s.
        self.assertEqual(10.5, demo.duration(session()))

    def test_the_session_holds_each_sample_on_a_line(self):
        run = session()
        text = demo.session_text(run)
        self.assertEqual(run, json.loads(text))
        lines = text.splitlines()
        sample_lines = [line for line in lines if line.startswith('  {"stage"')]
        self.assertEqual(len(run["samples"]), len(sample_lines))
        self.assertEqual(json.loads(sample_lines[-1]), run["samples"][-1])
        empty = dict(run, samples=[])
        self.assertEqual(empty, json.loads(demo.session_text(empty)))

    def test_the_page_has_cross_origin_isolation(self):
        work = pathlib.Path(self.enterContext(demo.tempfile.TemporaryDirectory()))
        (work / "index.html").write_text("<!doctype html>")
        pages = http.server.ThreadingHTTPServer(("127.0.0.1", 0), demo.handler_of(None, work))
        threading.Thread(target=pages.serve_forever, daemon=True).start()
        self.addCleanup(pages.server_close)
        self.addCleanup(pages.shutdown)
        with urllib.request.urlopen(f"http://127.0.0.1:{pages.server_address[1]}/index.html") as answer:
            self.assertEqual("same-origin", answer.headers["Cross-Origin-Opener-Policy"])
            self.assertEqual("require-corp", answer.headers["Cross-Origin-Embedder-Policy"])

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
