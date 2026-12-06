"""Tests of tools/rest_chart.py: its reading of the REST benchmark's report, which
tools/rest_bench/rest_bench_report.py writes here, and the chart it draws (tools/scripts_test.sh)."""

import os
import pathlib
import re
import sys
import tempfile
import unittest
import unittest.mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))
sys.path.insert(0, str(pathlib.Path(__file__).parent / "rest_bench"))

import chart_text
import rest_bench_report
import rest_bench_report_test
import rest_chart

machine = "aarch64, Neoverse-N2"
versions = (
    "connect-zig abc1234; vanguard-go v0.6.0 on connect-go v2.0.2 and grpc-gateway v2.34.0, with go1.26.8; "
    "ASP.NET Core's transcoding 11.0.0 on .NET SDK 11.0.100; Envoy 1.40.2"
)
# Each server's peak of each call, in calls a second.
peaks = {
    "connect-zig": (280_000, 286_000, 239_000),
    "vanguard-go": (90_000, 63_000, 70_000),
    "grpc-gateway": (86_000, 70_000, 52_000),
    "aspnet": (43_000, 30_000, 24_000),
    "envoy": (15_000, None, 14_000),
}
reason = "its transcoder takes response_body only for a field of type google.api.HttpBody"
# The steps of the climbs: connect-zig holds 250,000 a second of get, below a failure; ASP.NET
# Core holds at least 35,000 of list, a floor; grpc-gateway holds 60,000 of create, above its
# peak; and Envoy's first step of get fails.
steps = [
    ("connect-zig", "get", 250_000, "pass"),
    ("connect-zig", "get", 270_000, "latency"),
    ("aspnet", "list", 35_000, "pass"),
    ("grpc-gateway", "create", 60_000, "pass"),
    ("grpc-gateway", "create", 66_000, "latency"),
    ("envoy", "get", 7_500, "latency"),
]


def results_text(rounds=3):
    """The results of `rounds` rounds, each with the same peaks, as tools/rest_bench_check.sh
    writes them."""
    lines = []
    for round_number in range(1, rounds + 1):
        for server, rates in peaks.items():
            for call, rate in zip(rest_chart.calls, rates, strict=True):
                if rate is not None:
                    lines.append(rest_bench_report_test.peak_line(round_number, server, call, rate))
        lines += [rest_bench_report_test.step_line(round_number, *step) for step in steps]
    return "".join(lines) + f"skip envoy list {reason}\n"


def report_text(rounds=3):
    """What tools/rest_bench/rest_bench_report.py prints of those results."""
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "results")
        pathlib.Path(path).write_text(results_text(rounds))
        arguments = ["h2load 1", "oha 1", versions, "a placement", str(rounds), "64", "10", "5"]
        with unittest.mock.patch.object(rest_bench_report.machine, "machine", return_value=f"{machine}, 4 CPUs"):
            return rest_bench_report.report(path, rest_bench_report_test.ticks, arguments)


def read(text):
    with tempfile.NamedTemporaryFile("w", suffix=".md") as file:
        file.write(text + "\n")
        file.flush()
        return rest_chart.read(file.name)


class RestChartTest(unittest.TestCase):
    def test_reads_each_peak_and_each_call_not_served(self):
        report = read(report_text())
        self.assertEqual(report.peaks[("connect-zig", "list")], 286_000)
        self.assertEqual(report.peaks[("envoy", "create")], 14_000)
        self.assertEqual(report.skips, {("envoy", "list"): reason})
        self.assertIsNone(rest_chart.missing(report))

    def test_reads_the_rate_held_and_no_rate_where_no_step_held(self):
        report = read(report_text())
        self.assertEqual(
            report.held,
            {("connect-zig", "get"): 250_000, ("aspnet", "list"): 35_000, ("grpc-gateway", "create"): 60_000},
        )

    def test_a_tick_marks_each_rate_held(self):
        report = read(report_text())
        svg = rest_chart.draw(report, "7", "abc1234", "v0.9.2")
        # The legend's tick, then one on each bar whose climb held a step.
        self.assertEqual(svg.count('<line class="held"'), 1 + len(report.held))
        x = rest_chart.Layout(report, rest_chart.chart_change.Change(None, machine), 5).x(250_000)
        self.assertIn(f'<line class="held" x1="{x:.1f}"', svg)

    def test_a_label_starts_past_a_tick_beyond_its_bar(self):
        report = read(report_text())
        svg = rest_chart.draw(report, "7", "abc1234", "v0.9.2")
        tick = rest_chart.Layout(report, rest_chart.chart_change.Change(None, machine), 5).x(60_000)
        label = re.search(r'<text class="val" x="([0-9.]+)"[^>]*>52,000<', svg)
        self.assertGreater(float(label.group(1)), tick)

    def test_the_axis_holds_the_previous_tag_value(self):
        report = read(report_text())
        previous = {"version": 1, "tag": "v0.4.0", "machine": machine, "values": {"get": {"value": 400_000}}}
        change = rest_chart.chart_change.Change(previous, machine)
        self.assertEqual(rest_chart.Layout(report, change, 5).high, 400_000)
        self.assertEqual(chart_text.faults(rest_chart.draw(report, "7", "abc1234", "v0.9.2", change)), [])

    def test_a_change_counts_against_vanguard_go(self):
        report = read(report_text())
        change = rest_chart.chart_change.Change(None, machine)
        rest_chart.draw(report, "7", "abc1234", "v0.9.2", change)
        self.assertEqual(change.records["list"]["reference"], {"label": "vanguard-go", "value": 63_000})

    def test_reads_the_machine_the_rounds_and_the_versions(self):
        report = read(report_text())
        self.assertEqual((report.machine, report.rounds), (machine, 3))
        self.assertEqual(
            report.versions,
            {"vanguard-go": "v0.6.0", "grpc-gateway": "v2.34.0", "aspnet": "11.0.0", "envoy": "1.40.2"},
        )

    def test_reads_a_log_that_github_wrote(self):
        report = read(chart_text.github_log(report_text()))
        self.assertEqual(report.peaks[("aspnet", "get")], 43_000)
        self.assertEqual(report.machine, machine)

    def test_a_ratio_is_over_the_fastest_other_server_that_serves_the_call(self):
        report = read(report_text())
        self.assertAlmostEqual(rest_chart.times_next(report, "get"), 280_000 / 90_000)
        self.assertAlmostEqual(rest_chart.times_next(report, "list"), 286_000 / 70_000)

    def test_the_chart_gives_the_range_of_ratios_and_why_a_bar_is_absent(self):
        svg = rest_chart.draw(read(report_text()), "7", "abc1234", "v0.9.2")
        self.assertIn("connect-zig serves 3.1 to 4.1 times the REST calls of the next fastest transcoder", svg)
        self.assertIn(f"Envoy serves no list call: {reason}.", svg)
        self.assertIn("the median of 3 rounds", svg)
        self.assertEqual(svg.count(">not served</text>"), 1)
        self.assertEqual(chart_text.faults(svg), [])

    def test_one_round_says_so(self):
        svg = rest_chart.draw(read(report_text(rounds=1)), "7", "abc1234", "v0.9.2")
        self.assertIn("64 connections, one round.", svg)

    def test_a_server_with_no_peak_and_no_reason_stops_the_chart(self):
        text = "\n".join(line for line in report_text().split("\n") if not line.startswith("| grpc-gateway"))
        self.assertEqual(rest_chart.missing(read(text)), "grpc-gateway get")
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "report.md")
            pathlib.Path(path).write_text(text)
            arguments = ["rest_chart.py", path, "1", "abc", "v0.9.2", os.path.join(folder, "out.svg")]
            with unittest.mock.patch.object(sys, "argv", arguments), self.assertRaises(SystemExit) as stop:
                rest_chart.main()
        self.assertIn("grpc-gateway get", str(stop.exception))


if __name__ == "__main__":
    unittest.main()
