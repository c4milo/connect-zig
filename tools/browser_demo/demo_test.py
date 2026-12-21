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
import types
import unittest
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import demo

TIMELINE = pathlib.Path(__file__).parent / "page" / "timeline.js"
LATENCY_JS = pathlib.Path(__file__).parent / "page" / "latency.js"
# Prints what timeline.js gives for the session of the first argument: each point, each stage's
# window, the second stage's rate, and the frame once the second argument's count of points is
# known.
SCRIPT = """
const timeline = await import(process.argv[1]);
const session = JSON.parse(process.argv[2]);
const all = timeline.points(session);
const shown = Number(process.argv[3]);
const frame = timeline.frame(session, all, shown, shown === all.length);
const windows = timeline.windows(session);
// JSON has no NaN: it stays in the output as a text, so that a test does not read it as null.
const text = (key, value) => (typeof value === "number" && !Number.isFinite(value) ? String(value) : value);
console.log(JSON.stringify({ all, windows, rate: timeline.stageRate(session, 1), frame }, text));
"""
# Prints what latency.js gives: the bucket of each time of the first argument, in milliseconds,
# the time of each bucket of the second, and for the histogram of the third its p50, p99, p99.9,
# longest time, packed form, and the histogram that its packed form gives back.
LATENCY_SCRIPT = """
const latency = await import(process.argv[1]);
const [times, buckets, counts] = process.argv.slice(2).map((argument) => JSON.parse(argument));
const histogram = latency.empty();
for (const [bucket, count] of counts) histogram[bucket] = count;
const packed = latency.pack(histogram);
console.log(JSON.stringify({
  buckets: times.map(latency.bucketOf),
  times: buckets.map(latency.timeOf),
  p50: latency.percentile(histogram, 0.5),
  p99: latency.percentile(histogram, 0.99),
  p999: latency.percentile(histogram, 0.999),
  longest: latency.longest(histogram),
  packed,
  same: JSON.stringify(latency.unpack(packed)) === JSON.stringify(histogram),
}));
"""
SAMPLE_MS = 250
BUCKETS = 289
PER_DOUBLING = 16


def time_of(bucket):
    """The time of a bucket of page/latency.js in milliseconds: the upper bound, 4 µs times 2^(b/16)."""
    return 4 * 2 ** (min(bucket, BUCKETS - 2) / PER_DOUBLING) / 1000


def packed(counts):
    """A histogram of page/latency.js with `counts[bucket]` times in each bucket it names, packed:
    the first bucket with a time, then each count up to the last bucket with a time."""
    if not counts:
        return []
    first, last = min(counts), max(counts)
    return [first] + [counts.get(bucket, 0) for bucket in range(first, last + 1)]


def warm_then_steady(index):
    """The peak stage's echoes so far after `index` samples: 250 a sample, all in bucket 200,
    through the 2 s of warm-up, then 1,000 a sample, 980 in bucket 100, 18 in bucket 150, and 2 in
    bucket 170."""
    warm = min(index, 8)
    steady = max(0, index - 8)
    received = 125 * warm + 500 * steady
    counts = {100: 980 * steady, 150: 18 * steady, 170: 2 * steady, 200: 250 * warm}
    return [received, received], {bucket: count for bucket, count in counts.items() if count}


def samples(stage, steps, network=True, server=0.2, **extra):
    """A stage's samples, one each 250 ms from 0: each step's echoes of each call and times, the
    server at `server` of a core, and `extra`'s keys, where a list holds one value a sample."""
    result = []
    for index, (received, counts) in enumerate(steps):
        taken = {"stage": stage, "ms": index * SAMPLE_MS, "received": received, "latency": packed(counts)}
        taken["wall_s"] = 10 + stage + index * 0.25
        taken["server_s"] = 1 + index * 0.25 * server
        if network:
            taken["network_s"] = 2 + index * 0.25
        for key, values in extra.items():
            taken[key] = values[index]
        result.append(taken)
    return result


def session():
    """Four stages: a closed loop of one call for 0.25 s, the peak of two calls of 1,024-byte
    messages over 3 s, and open loops at half and at 0.9 of the peak's rate for 0.25 s each."""
    stages = [
        {"workers": 1, "streams": 1, "inFlight": 1, "bytes": 64, "seconds": 0.25},
        {"workers": 1, "streams": 2, "inFlight": 16, "bytes": 1024, "seconds": 3},
        {"workers": 1, "streams": 1, "pace": 0.5, "of": 1, "bytes": 64, "seconds": 0.25},
        {"workers": 1, "streams": 1, "pace": 0.9, "of": 1, "bytes": 64, "seconds": 0.25},
    ]
    taken = samples(0, [([0], {}), ([100], {10: 98, 40: 2})], network=False)
    taken += samples(1, [warm_then_steady(index) for index in range(13)])
    lag = [packed({}), packed({3: 45, 9: 5})]
    taken += samples(2, [([0], {}), ([50], {20: 50})], server=0.4, offered=[2000, 2000], lag=lag)
    lag = [packed({}), packed({4: 90})]
    taken += samples(3, [([0], {}), ([90], {25: 90})], offered=[3600, 3600], lag=lag)
    timing = {"lead_s": 1.5, "hold_s": 7.0, "speed": 2}
    return {"meta": {}, "timing": timing, "sample_ms": SAMPLE_MS, "stages": stages, "samples": taken}


def window(stage, rate, counts):
    """One run's window of a stage: `rate` echoes in one second, with `counts` as their times."""
    start = {"stage": stage, "ms": 0, "received": [0], "latency": []}
    return {"from": start, "to": {"stage": stage, "ms": 1000, "received": [rate], "latency": packed(counts)}}


def node(script, *arguments):
    command = ["node", "--input-type=module", "-e", script, *arguments]
    return json.loads(subprocess.run(command, check=True, capture_output=True, text=True).stdout)


def timeline(shown, run=None):
    return node(SCRIPT, TIMELINE.as_uri(), json.dumps(run or session()), str(shown))


def latency(times, buckets, counts):
    return node(LATENCY_SCRIPT, LATENCY_JS.as_uri(), *map(json.dumps, [times, buckets, list(counts.items())]))


def close(test, expected, spread):
    """Checks a spread's median, least, and most against those of `expected`."""
    test.assertEqual(sorted(expected), sorted(spread))
    for key, value in expected.items():
        if value is None:
            test.assertIsNone(spread[key])
        else:
            test.assertAlmostEqual(value, spread[key])


def same(test, value, spread):
    """Checks a spread of one run: its median, least, and most are each `value`."""
    close(test, {"median": value, "least": value, "most": value}, spread)


@unittest.skipUnless(shutil.which("node"), "no node on the path")
class TimelineTest(unittest.TestCase):
    def test_a_point_counts_the_last_second_and_the_run(self):
        points = timeline(0)["all"]
        self.assertEqual(15, len(points))
        self.assertAlmostEqual(400, points[0]["rate"])
        # The peak's first point has one interval behind it: 250 echoes in 250 ms.
        self.assertAlmostEqual(1000, points[1]["rate"])
        # Its last counts the last four intervals: 4,000 echoes in one second.
        self.assertAlmostEqual(4000, points[12]["rate"])
        self.assertAlmostEqual(4000 * 1024 / (1024 * 1024), points[12]["mib"])
        # A stage's echoes follow those of each stage before it in the run's count.
        self.assertEqual([100, 350, 6100, 6150, 6240], [points[index]["echoes"] for index in [0, 1, 12, 13, 14]])
        self.assertEqual([None, None, 2000, 3600], [points[index]["offered"] for index in [0, 12, 13, 14]])

    def test_a_share_is_cpu_seconds_over_the_clock(self):
        points = timeline(0)["all"]
        self.assertAlmostEqual(0.2, points[12]["server"])
        self.assertAlmostEqual(1.0, points[12]["network"])
        # The recorder took no reading of the network process in the first stage.
        self.assertAlmostEqual(0.2, points[0]["server"])
        self.assertIsNone(points[0]["network"])

    def test_a_point_times_the_echoes_of_the_last_second(self):
        points = timeline(0)["all"]
        self.assertAlmostEqual(time_of(10), points[0]["p50"])
        self.assertAlmostEqual(time_of(40), points[0]["p99"])
        # The peak's tenth point holds 500 echoes of the warm-up in bucket 200, and 2,000 after
        # it: 1,960 in bucket 100, 36 in 150, and 4 in 170. So the 1,250th time is in bucket 100,
        # and the 2,475th in bucket 200.
        self.assertAlmostEqual(time_of(100), points[10]["p50"])
        self.assertAlmostEqual(time_of(200), points[10]["p99"])
        self.assertAlmostEqual(time_of(100), points[12]["p50"])
        self.assertAlmostEqual(time_of(150), points[12]["p99"])

    def test_a_window_leaves_out_the_first_two_seconds(self):
        result = timeline(0)
        # The peak's samples are 2 to 14, and the one at 2 s is the eleventh of the session.
        expected = [{"from": 0, "to": 1}, {"from": 10, "to": 14}, {"from": 15, "to": 16}]
        self.assertEqual(expected, result["windows"][:3])
        self.assertAlmostEqual(4000, result["rate"])
        # A stage whose only sample at 2 s or later is its last starts at its first, and a stage
        # with one sample has no window.
        run = session()
        run["samples"] = run["samples"][:11] + run["samples"][15:16]
        self.assertEqual([{"from": 2, "to": 10}, None], timeline(0, run)["windows"][1:3])

    def test_the_summary_measures_each_window(self):
        frame = timeline(15)["frame"]
        self.assertTrue(frame["done"])
        idle, peak, half, _ = frame["summary"]
        self.assertEqual(1, peak["runs"])
        same(self, 4000, peak["rate"])
        same(self, 4000 * 1024 / (1024 * 1024), peak["mib"])
        same(self, 0.2, peak["server"])
        same(self, 1.0, peak["network"])
        # The warm-up's times in bucket 200 stay out: 3,920 in bucket 100, 72 in bucket 150, and
        # 8 in bucket 170. The 3,960th time is in bucket 150, and the 3,996th in bucket 170.
        same(self, time_of(100), peak["p50"])
        same(self, time_of(150), peak["p99"])
        same(self, time_of(170), peak["p999"])
        same(self, time_of(170), peak["longest"])
        same(self, None, peak["offered"])
        same(self, None, peak["late"])
        same(self, 400, idle["rate"])
        same(self, None, idle["network"])
        same(self, 200, half["rate"])
        same(self, 2000, half["offered"])
        # The open loop's lag: 45 messages in bucket 3 and 5 in bucket 9; the 50th is in bucket 9.
        same(self, time_of(9), half["late"])

    def test_the_headline_names_the_peak_the_idle_and_the_most_load(self):
        headline = timeline(15)["frame"]["headline"]
        self.assertEqual(1024, headline["peak"]["stage"]["bytes"])
        self.assertEqual(1, headline["idle"]["stage"]["inFlight"])
        self.assertEqual(0.9, headline["loaded"]["stage"]["pace"])
        same(self, time_of(25), headline["loaded"]["p99"])

    def test_the_summary_gives_the_median_and_the_range_of_the_runs(self):
        run = session()
        rest = [window(2, 10, {}), window(3, 10, {})]
        run["runs"] = [
            [window(0, 100, {}), window(1, 3000, {50: 10}), *rest],
            [None, window(1, 5000, {70: 10}), *rest],
            [window(0, 300, {}), window(1, 4000, {60: 10}), *rest],
        ]
        idle, peak, _, _ = timeline(15, run)["frame"]["summary"]
        self.assertEqual(3, peak["runs"])
        close(self, {"median": 4000, "least": 3000, "most": 5000}, peak["rate"])
        close(self, {"median": time_of(60), "least": time_of(50), "most": time_of(70)}, peak["p99"])
        # A run with no window of a stage does not count for it, and the median of two runs is
        # the mean of both.
        self.assertEqual(2, idle["runs"])
        close(self, {"median": 200, "least": 100, "most": 300}, idle["rate"])
        same(self, None, idle["p50"])

    def test_a_frame_shows_the_points_so_far(self):
        frame = timeline(5)["frame"]
        self.assertFalse(frame["done"])
        self.assertEqual(5, len(frame["points"]))
        self.assertAlmostEqual(1000, frame["last"]["rate"])
        self.assertIsNone(frame["summary"])
        self.assertIsNone(frame["headline"])
        self.assertEqual(0, timeline(0)["frame"]["last"]["echoes"])

    def test_a_session_with_no_times_shows_none(self):
        run = session()
        for sample in run["samples"]:
            del sample["latency"]
            sample.pop("lag", None)
        frame = timeline(15, run)["frame"]
        self.assertIsNone(frame["points"][4]["p50"])
        same(self, None, frame["summary"][1]["p99"])
        same(self, None, frame["summary"][2]["late"])
        same(self, 4000, frame["summary"][1]["rate"])


@unittest.skipUnless(shutil.which("node"), "no node on the path")
class LatencyTest(unittest.TestCase):
    def test_a_time_takes_the_bucket_whose_bound_is_above_it(self):
        step = 2 ** (1 / PER_DOUBLING)
        # The last bucket starts at 4 µs times 2^(287/16): 1,004.12 ms.
        times = [0, 0.0039, 0.004, 0.004 * step * 0.999, 0.004 * step * 1.001, 0.008, 0.1, 1, 1004, 1005, 10000]
        result = latency(times, [], {})
        self.assertEqual([0, 0, 1, 1, 2, 17, 75, 128, 287, 288, 288], result["buckets"])

    def test_a_bucket_stands_for_its_upper_bound(self):
        result = latency([0.1, 2.5], [0, 1, 17, 287, 288], {})
        self.assertEqual([time_of(bucket) for bucket in [0, 1, 17, 287, 287]], result["times"])
        # A time is at most one bucket, 4.4%, under the time that stands for it.
        for time, bucket in zip([0.1, 2.5], result["buckets"], strict=True):
            self.assertLessEqual(time, time_of(bucket))
            self.assertGreater(time * 2 ** (1 / PER_DOUBLING), time_of(bucket))

    def test_a_percentile_is_the_bucket_of_its_rank(self):
        # 1,000 times: the 500th is in bucket 5, the 990th in bucket 7, and the 999th in bucket 8.
        result = latency([], [], {5: 500, 6: 480, 7: 18, 8: 2})
        self.assertAlmostEqual(time_of(5), result["p50"])
        self.assertAlmostEqual(time_of(7), result["p99"])
        self.assertAlmostEqual(time_of(8), result["p999"])
        self.assertAlmostEqual(time_of(8), result["longest"])
        # 3 times: the rank of the p50 is 1.5, which rounds up to the 2nd time, and that of the
        # p99 is 2.97, the 3rd time.
        result = latency([], [], {5: 1, 6: 1, 7: 1})
        self.assertAlmostEqual(time_of(6), result["p50"])
        self.assertAlmostEqual(time_of(7), result["p99"])
        nothing = latency([], [], {})
        self.assertIsNone(nothing["p50"])
        self.assertIsNone(nothing["longest"])

    def test_a_histogram_packs_from_its_first_to_its_last_time(self):
        result = latency([], [], {5: 2, 7: 1})
        self.assertEqual([5, 2, 0, 1], result["packed"])
        self.assertTrue(result["same"])
        result = latency([], [], {0: 3, 288: 1})
        self.assertEqual(290, len(result["packed"]))
        self.assertTrue(result["same"])
        self.assertEqual([], latency([], [], {})["packed"])


# Whether this system gives each process's parent and CPU time as files, as Linux does.
PROC = pathlib.Path("/proc/self/stat").exists()


class DemoTest(unittest.TestCase):
    def test_the_duration_gives_each_point_one_interval_at_the_speed(self):
        # 15 samples follow another of their stage: 1.5 s, 15 intervals of 0.25 s at twice the
        # speed, and 7 s.
        self.assertEqual(10.4, demo.duration(session()))

    def test_the_session_holds_each_run_and_sample_on_a_line(self):
        run = session()
        run["runs"] = [[None, window(1, 10, {})], [window(0, 20, {}), window(1, 5, {})]]
        text = demo.session_text(run)
        self.assertEqual(run, json.loads(text))
        lines = text.splitlines()
        sample_lines = [line for line in lines if line.startswith('  {"stage"')]
        self.assertEqual(len(run["samples"]), len(sample_lines))
        self.assertEqual(json.loads(sample_lines[-1]), run["samples"][-1])
        run_lines = [line for line in lines if line.startswith("  [")]
        self.assertEqual([json.loads(line.rstrip(",")) for line in run_lines], run["runs"])
        empty = dict(session(), samples=[])
        self.assertEqual(empty, json.loads(demo.session_text(empty)))

    def test_a_run_keeps_the_samples_of_each_window(self):
        # The recorder keeps each sample's time to 0.1 ms, and the page names the times it took.
        taken = session()["samples"]
        names = [None, {"from": {"stage": 1, "ms": 2000.0399}, "to": {"stage": 1, "ms": 2999.98}}]
        recorder = types.SimpleNamespace(samples=taken, result={"windows": names})
        self.assertEqual([None, {"from": taken[10], "to": taken[14]}], demo.windows_of(recorder))

    def test_the_session_replays_the_run_of_the_median_peak(self):
        stages = session()["stages"]
        runs = [[window(0, 9000, {}), window(1, rate, {})] for rate in [4000, 3000, 6000, 5000, 1000]]
        self.assertAlmostEqual(4000, demo.peak_rate(runs[0], stages))
        self.assertEqual(0, demo.median_run(runs, stages))
        # Of an even count of runs, the higher of the two in the middle.
        self.assertEqual(2, demo.median_run(runs[1:], stages))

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
        self.assertIn('data-duration="10.4"', page)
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
