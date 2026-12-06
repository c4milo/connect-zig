"""Tests of tools/rest_bench/rest_bench_report.py: the medians, the rates held, and the tables
(tools/scripts_test.sh)."""

import os
import pathlib
import sys
import tempfile
import unittest
import unittest.mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import rest_bench_report

ticks = 100


def peak_line(round_number, server, call, rate, upstream=-1):
    """A peak of 10 s: p50 1 ms, p99 3 ms, 2 s of the server's CPU and 64 MiB."""
    return f"peak {round_number} {server} {call} {rate} {rate * 10} 1000 3000 200 {upstream} 65536\n"


def step_line(round_number, server, call, rate, verdict):
    return f"step {round_number} {server} {call} {rate} {rate * 5} {rate}.0 1.0 2.5 0 {verdict} 0.4 100\n"


class ReportTest(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.folder.name, "results")

    def tearDown(self):
        self.folder.cleanup()

    def write(self, *lines):
        with open(self.path, "w") as file:
            file.writelines(lines)

    def test_the_median_peak_is_the_middle_round(self):
        self.write(
            peak_line(1, "connect-zig", "get", 900),
            peak_line(2, "connect-zig", "get", 1200),
            peak_line(3, "connect-zig", "get", 1000),
        )
        peaks, _ = rest_bench_report.read(self.path)
        self.assertEqual(rest_bench_report.median_peak(peaks)["round"], 3)

    def test_an_even_count_takes_the_lower_middle(self):
        self.write(peak_line(1, "envoy", "get", 900), peak_line(2, "envoy", "get", 1200))
        peaks, _ = rest_bench_report.read(self.path)
        self.assertEqual(rest_bench_report.median_peak(peaks)["rate"], 900)

    def steps(self, *pairs):
        self.write(*(step_line(1, "aspnet", "get", rate, verdict) for rate, verdict in pairs))
        return rest_bench_report.read(self.path)[1]

    def test_a_step_held_below_a_failure_is_exact(self):
        best, mark = rest_bench_report.held(self.steps((500, "pass"), (700, "latency"), (600, "pass")))
        self.assertEqual((best["rate"], mark), (600, ""))

    def test_a_step_held_below_a_load_failure_is_a_floor(self):
        best, mark = rest_bench_report.held(self.steps((500, "pass"), (600, "load")))
        self.assertEqual((best["rate"], mark), (500, "≥ "))

    def test_the_lowest_failure_above_decides_the_mark(self):
        best, mark = rest_bench_report.held(self.steps((500, "pass"), (700, "load"), (600, "latency")))
        self.assertEqual((best["rate"], mark), (500, ""))

    def test_a_climb_with_no_failure_is_a_floor(self):
        best, mark = rest_bench_report.held(self.steps((500, "pass"), (600, "pass")))
        self.assertEqual((best["rate"], mark), (600, "≥ "))

    def test_a_climb_with_no_pass_holds_nothing(self):
        self.assertEqual(rest_bench_report.held(self.steps((500, "short"))), (None, ""))

    def test_the_report_gives_a_ratio_and_a_row_for_each_server(self):
        self.write(
            peak_line(1, "connect-zig", "get", 3000),
            peak_line(1, "envoy", "get", 1000, upstream=300),
            step_line(1, "connect-zig", "get", 2400, "pass"),
            step_line(1, "connect-zig", "get", 2700, "latency"),
            step_line(1, "envoy", "get", 500, "latency"),
        )
        with unittest.mock.patch.object(rest_bench_report.machine, "machine", return_value="a machine"):
            text = rest_bench_report.report(
                self.path, ticks, ["h2load 1", "oha 1", "servers", "a placement", "1", "64", "10", "5"]
            )
        self.assertIn("| Call | envoy |", text)
        self.assertIn("| get | 3.00x |", text)
        # 2 s of CPU over 30,000 calls, and 3 s of the upstream's over 10,000.
        self.assertIn("| connect-zig | 3,000 | 1.00 / 3.00 ms | 66.7 µs | 2,400, p99 2.5 ms | 64.0 MiB |", text)
        self.assertIn(
            "| envoy | 1,000 | 1.00 / 3.00 ms | 200.0 µs, and 300.0 µs on the upstream "
            "| none: 500 a second ended as latency |",
            text,
        )

    def test_a_climb_with_no_pass_names_its_lowest_step(self):
        text = rest_bench_report.held_text(self.steps((700, "short"), (500, "latency")))
        self.assertEqual(text, "none: 500 a second ended as latency")

    def test_a_server_with_no_climb_says_so(self):
        self.assertEqual(rest_bench_report.held_text([]), "no step")

    def test_a_call_that_a_server_does_not_serve_gives_its_reason(self):
        self.write(
            peak_line(1, "connect-zig", "list", 3000),
            peak_line(1, "envoy", "get", 1000),
            "skip envoy list Envoy takes no such rule\n",
        )
        with unittest.mock.patch.object(rest_bench_report.machine, "machine", return_value="a machine"):
            text = rest_bench_report.report(
                self.path, ticks, ["h2load 1", "oha 1", "servers", "a placement", "1", "64", "10", "5"]
            )
        self.assertIn("| list | not served |", text)
        self.assertIn("| envoy | not served: Envoy takes no such rule | | | | |", text)

    def test_the_peak_command_prints_the_median(self):
        self.write(peak_line(1, "envoy", "get", 900), peak_line(1, "envoy", "list", 100))
        peaks, _ = rest_bench_report.read(self.path)
        self.assertEqual(rest_bench_report.median_peak(rest_bench_report.of(peaks, "envoy", "list"))["rate"], 100)


if __name__ == "__main__":
    unittest.main()
