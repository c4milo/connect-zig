"""Tests of tools/transcoding_chart.py: its reading of the transcoding benchmark's report, which
tools/transcoding_bench/transcoding_bench_report.py writes here, and the chart it draws (tools/scripts_test.sh)."""

import os
import pathlib
import re
import sys
import tempfile
import unittest
import unittest.mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))
sys.path.insert(0, str(pathlib.Path(__file__).parent / "transcoding_bench"))

import chart_text
import transcoding_bench_report
import transcoding_bench_report_test
import transcoding_chart

machine = "aarch64, Neoverse-N2"
versions = (
    "connect-zig abc1234; vanguard-go v0.6.0 on connect-go v2.0.2 and grpc-gateway v2.34.0, with go1.26.8; "
    "ASP.NET Core's transcoding 11.0.0 on .NET SDK 11.0.100; Envoy 1.40.2; "
    "rest_over_grpc 0.3.2 on tonic 0.14.9 and hyper 1.13.1, with rustc 1.95.0"
)
# Each server's peak of each call, in calls a second.
peaks = {
    "connect-zig": (280_000, 286_000, 239_000),
    "vanguard-go": (90_000, 63_000, 70_000),
    "grpc-gateway": (86_000, 70_000, 52_000),
    "aspnet": (43_000, 30_000, 24_000),
    "envoy": (15_000, None, 14_000),
    "rest_over_grpc": (60_000, 50_000, 45_000),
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


# The SVG prints each coordinate to a tenth of a pixel, so a coordinate read back is off by half
# of that at most.
printed = 0.05
# connect-zig's peak in each round, as a share of its median: the other servers' stay the same.
spread = (0.9, 1.0, 1.1)


def round_peaks(round_number, share, idle):
    """The peaks of one round: connect-zig's at `share` of its peaks. Each peak of `idle`, a set of
    a server and a call, ran its core 60% of each second."""
    lines = []
    for server, rates in peaks.items():
        scale = share if server == "connect-zig" else 1
        for call, rate in zip(transcoding_chart.calls, rates, strict=True):
            if rate is None:
                continue
            cpu = 600 if (server, call) in idle else 1000
            # A quarter of the CPU time in user code: the chart reads a row with the split as one
            # without it (design §8 step 64).
            split = (cpu // 4, cpu - cpu // 4)
            lines.append(
                transcoding_bench_report_test.peak_line(
                    round_number, server, call, round(rate * scale), cpu=cpu, split=split
                )
            )
    return lines


def results_text(rounds=3, shares=None, idle=()):
    """The results of `rounds` rounds, as tools/transcoding_bench_check.sh writes them: each round with
    the same peaks, or connect-zig's at `shares` of them, and a core 60% busy at each peak of `idle`."""
    lines = []
    for round_number in range(1, rounds + 1):
        lines += round_peaks(round_number, shares[round_number - 1] if shares else 1, idle)
        lines += [transcoding_bench_report_test.step_line(round_number, *step) for step in steps]
    return "".join(lines) + f"skip envoy list {reason}\n"


def report_text(rounds=3, shares=None, idle=()):
    """What tools/transcoding_bench/transcoding_bench_report.py prints of those results."""
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "results")
        pathlib.Path(path).write_text(results_text(rounds, shares, idle))
        arguments = ["h2load 1", "oha 1", versions, "a placement", str(rounds), "64", "10", "5"]
        with unittest.mock.patch.object(transcoding_bench_report.machine, "machine", return_value=f"{machine}, 4 CPUs"):
            return transcoding_bench_report.report(path, transcoding_bench_report_test.ticks, arguments)


def read(text):
    with tempfile.NamedTemporaryFile("w", suffix=".md") as file:
        file.write(text + "\n")
        file.flush()
        return transcoding_chart.read(file.name)


class TranscodingChartTest(unittest.TestCase):
    def test_reads_each_peak_and_each_call_not_served(self):
        report = read(report_text())
        self.assertEqual(report.peaks[("connect-zig", "list")], 286_000)
        self.assertEqual(report.peaks[("envoy", "create")], 14_000)
        self.assertEqual(report.skips, {("envoy", "list"): reason})
        self.assertIsNone(transcoding_chart.missing(report))

    def test_reads_the_rate_held_and_no_rate_where_no_step_held(self):
        report = read(report_text())
        self.assertEqual(
            report.held,
            {("connect-zig", "get"): 250_000, ("aspnet", "list"): 35_000, ("grpc-gateway", "create"): 60_000},
        )

    def test_a_tick_marks_each_rate_held(self):
        report = read(report_text())
        svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2")
        # The legend's tick, then one on each bar whose climb held a step.
        self.assertEqual(svg.count('<line class="held"'), 1 + len(report.held))
        x = transcoding_chart.Layout(report, transcoding_chart.chart_change.Change(None, machine), 5).x(250_000)
        self.assertIn(f'<line class="held" x1="{x:.1f}"', svg)

    def test_a_label_starts_past_its_bar_its_dots_and_its_tick(self):
        report = read(report_text(shares=spread))
        svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2")
        layout = transcoding_chart.Layout(report, transcoding_chart.chart_change.Change(None, machine), 7)
        # grpc-gateway's create held 60,000, past its bar of 52,000.
        label = float(re.search(r'<text class="val" x="([0-9.]+)"[^>]*>52,000<', svg).group(1))
        self.assertGreaterEqual(label, layout.x(60_000) + 1 + transcoding_chart.label_gap - printed)
        # ASP.NET Core's list held a floor of 35,000: the label starts past the arrow too, which
        # runs 3 px past its start.
        label = float(re.search(r'<text class="val" x="([0-9.]+)"[^>]*>30,000<', svg).group(1))
        arrow = re.search(r'<path class="floor" d="M([0-9.]+),', svg)
        self.assertGreaterEqual(label, float(arrow.group(1)) + 3 + transcoding_chart.label_gap - 2 * printed)
        # connect-zig's get: its label starts past its last dot, at 308,000.
        label = float(re.search(r'<text class="val" x="([0-9.]+)"[^>]*>280,000, ', svg).group(1))
        self.assertGreater(label, layout.x(308_000) + transcoding_chart.dot_r)

    def test_a_dot_marks_each_round_when_the_rounds_differ(self):
        svg = transcoding_chart.draw(read(report_text(shares=spread)), "7", "abc1234", "v0.9.2")
        # The legend's dot, then three on each of connect-zig's three bars.
        self.assertEqual(svg.count('<circle class="round"'), 1 + 3 * 3)
        self.assertIn("The peak of one round</text>", svg)
        # One round has no dot, and no legend row for one.
        one = transcoding_chart.draw(read(report_text(rounds=1)), "7", "abc1234", "v0.9.2")
        self.assertNotIn("<circle", one)
        self.assertNotIn("The peak of one round", one)

    def test_the_label_names_the_next_fastest_server_and_the_range_of_the_rounds(self):
        svg = transcoding_chart.draw(read(report_text(shares=spread)), "7", "abc1234", "v0.9.2")
        # 252,000, 280,000, and 308,000 over vanguard-go's 90,000.
        self.assertIn(">280,000, 3.1× vanguard-go (2.8 to 3.4)<", svg)
        self.assertIn(">286,000, 4.1× grpc-gateway (3.7 to 4.5)<", svg)

    def test_a_range_whose_ends_round_to_the_same_tenth_gives_hundredths(self):
        svg = transcoding_chart.draw(read(report_text(shares=(0.99, 1.0, 1.01))), "7", "abc1234", "v0.9.2")
        # 277,200 and 282,800 over vanguard-go's 90,000: 3.08 and 3.14, which both round to 3.1.
        self.assertIn(">280,000, 3.1× vanguard-go (3.08 to 3.14)<", svg)
        # 4.04 and 4.13 over grpc-gateway's 70,000 round to two tenths, and stay in tenths.
        self.assertIn(">286,000, 4.1× grpc-gateway (4.0 to 4.1)<", svg)
        self.assertEqual(transcoding_chart.range_text(2.8, 3.4), "2.8 to 3.4")
        self.assertEqual(transcoding_chart.range_text(3.1, 3.1), "3.1")

    def test_a_ratio_under_2_gives_hundredths(self):
        report = read(report_text())
        # Step 59's chart of arm64: 1.1× and "1.1 to 1.2" in tenths.
        report.next["get"] = {"name": "rest_over_grpc", "ratio": 1.15, "low": 1.13, "high": 1.16}
        self.assertEqual(transcoding_chart.ratio_label(report, "get"), "1.15× rest_over_grpc (1.13 to 1.16)")
        self.assertEqual(transcoding_chart.range_text(1.58, 1.62), "1.58 to 1.62")
        self.assertEqual(transcoding_chart.range_text(1.6, 1.6), "1.60")
        # A range is in the places of its low end.
        self.assertEqual(transcoding_chart.range_text(1.9, 2.3), "1.90 to 2.30")
        self.assertEqual(transcoding_chart.range_text(2.0, 2.3), "2.0 to 2.3")
        for call, ratio in zip(transcoding_chart.calls, (1.15, 1.16, 1.16), strict=True):
            report.next[call]["ratio"] = ratio
        svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2")
        self.assertIn("connect-zig serves 1.15 to 1.16 times the transcoded calls", svg)
        self.assertIn(">280,000, 1.15× rest_over_grpc (1.13 to 1.16)<", svg)
        self.assertEqual(chart_text.faults(svg), [])

    def test_the_title_gives_hundredths_when_its_ends_round_to_the_same_tenth(self):
        report = read(report_text())
        for call, ratio in zip(transcoding_chart.calls, (1.58, 1.62, 1.6), strict=True):
            report.next[call]["ratio"] = ratio
        svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2")
        self.assertIn("connect-zig serves 1.58 to 1.62 times the transcoded calls", svg)

    def test_the_title_ends_with_the_architecture_that_the_log_names(self):
        # The machine line as tools/fullstack/machine.py writes it.
        text = report_text().replace(
            f"- Machine: {machine}, 4 CPUs", "- Machine: Neoverse-N2, 4 CPUs, Linux 6.8.0 on aarch64"
        )
        title = chart_text.title_of(chart_text.drawn(transcoding_chart, text, "1", "abc1234", "v0.9.2"))
        self.assertTrue(title.endswith(" times the transcoded calls of the next fastest transcoder, on arm64"), title)

    def test_a_floor_of_the_rate_held_has_an_arrow(self):
        report = read(report_text())
        self.assertEqual(report.floors, {("aspnet", "list")})
        self.assertEqual(transcoding_chart.draw(report, "7", "abc1234", "v0.9.2").count('<path class="floor"'), 1)

    def test_a_result_that_breaks_a_rule_has_a_mark_that_a_line_explains(self):
        report = read(report_text(idle={("envoy", "create"), ("vanguard-go", "get")}))
        # A core 60% busy breaks a rule. A rate held above its peak breaks none: ASP.NET Core's
        # list held 35,000 over 30,000, and grpc-gateway's create 60,000 over 52,000.
        self.assertEqual(set(report.flags), {("envoy", "create"), ("vanguard-go", "get")})
        svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2")
        self.assertEqual(svg.count(" †</text>"), 2)
        self.assertEqual(chart_text.unexplained_marks(svg, ["†"]), [])

    def test_a_local_run_says_so_and_names_no_model_the_machine_did_not_give(self):
        text = report_text().replace(f"- Machine: {machine}, 4 CPUs", "- Machine: -, 10 CPUs, 1 thread a core")
        report = read(text)
        self.assertEqual(report.machine, "10 CPUs")
        self.assertIn(
            "One local run ran all six, 10 CPUs.", transcoding_chart.draw(report, "local", "abc1234", "v0.9.2")
        )

    def test_a_call_with_no_ratio_stops_the_chart(self):
        # connect-zig failed its get, so the report gives no ratio of it.
        text = report_text().replace("| get | vanguard-go, 3.11x |", "| get | none |")
        self.assertNotEqual(text, report_text())
        self.assertEqual(transcoding_chart.missing(read(text)), "the ratio of get")
        self.assertIsNone(transcoding_chart.missing(read(report_text())))

    def test_a_report_of_another_commit_stops_the_chart(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "report.md")
            pathlib.Path(path).write_text(report_text())
            arguments = ["transcoding_chart.py", path, "1", "def5678", "v0.9.2", os.path.join(folder, "out.svg")]
            with unittest.mock.patch.object(sys, "argv", arguments), self.assertRaises(SystemExit) as stop:
                transcoding_chart.main()
            self.assertIn("measured connect-zig abc1234, not def5678", str(stop.exception))
            arguments[3] = "abc1234"
            with unittest.mock.patch.object(sys, "argv", arguments):
                transcoding_chart.main()
            self.assertTrue(os.path.exists(arguments[5]))

    def test_the_axis_holds_the_previous_tag_value(self):
        report = read(report_text())
        previous = {"version": 1, "tag": "v0.4.0", "machine": machine, "values": {"get": {"value": 400_000}}}
        change = transcoding_chart.chart_change.Change(previous, machine)
        self.assertEqual(transcoding_chart.Layout(report, change, 5).high, 400_000)
        svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2", change, architecture="x86-64")
        self.assertEqual(chart_text.faults(svg), [])

    def test_a_change_counts_against_vanguard_go(self):
        report = read(report_text())
        change = transcoding_chart.chart_change.Change(None, machine)
        transcoding_chart.draw(report, "7", "abc1234", "v0.9.2", change)
        self.assertEqual(change.records["list"]["reference"], {"label": "vanguard-go", "value": 63_000})

    def test_reads_the_machine_the_rounds_and_the_versions(self):
        report = read(report_text())
        self.assertEqual((report.machine, report.rounds), (machine, 3))
        self.assertEqual(
            report.versions,
            {
                "vanguard-go": "v0.6.0",
                "grpc-gateway": "v2.34.0",
                "aspnet": "11.0.0",
                "envoy": "1.40.2",
                "rest_over_grpc": "0.3.2",
            },
        )

    def test_reads_a_log_that_github_wrote(self):
        report = read(chart_text.github_log(report_text()))
        self.assertEqual(report.peaks[("aspnet", "get")], 43_000)
        self.assertEqual(report.machine, machine)

    def test_a_ratio_is_over_the_fastest_other_server_that_serves_the_call(self):
        report = read(report_text())
        self.assertAlmostEqual(transcoding_chart.times_next(report, "get"), 280_000 / 90_000, places=2)
        self.assertAlmostEqual(transcoding_chart.times_next(report, "list"), 286_000 / 70_000, places=2)
        self.assertEqual(report.next["list"]["name"], "grpc-gateway")

    def test_the_chart_gives_the_range_of_ratios_and_why_a_bar_is_absent(self):
        svg = transcoding_chart.draw(read(report_text()), "7", "abc1234", "v0.9.2")
        self.assertIn("connect-zig serves 3.1 to 4.1 times the transcoded calls of the next fastest transcoder", svg)
        self.assertIn(f"Envoy serves no list call: {reason}.", svg)
        self.assertIn("the median of 3 rounds", svg)
        self.assertEqual(svg.count(">not served</text>"), 1)
        self.assertEqual(chart_text.faults(svg), [])

    def test_the_legend_wraps_before_the_right_edge(self):
        report = read(report_text())
        layout = transcoding_chart.Layout(report, transcoding_chart.chart_change.Change(None, machine), 7)
        names = [[name for _, name, _ in row] for row in layout.legend_rows]
        self.assertEqual(names[1], ["rest_over_grpc 0.3.2"])
        self.assertEqual(sum(len(row) for row in names), len(transcoding_chart.servers))
        svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2")
        self.assertIn('class="legend" x="42" y="', svg.split("rest_over_grpc 0.3.2</text>")[0].rsplit("<text", 1)[1])
        self.assertEqual(chart_text.faults(svg), [])

    def test_the_plot_starts_as_far_under_two_rows_of_names_as_under_one(self):
        report = read(report_text())

        def gap():
            svg = transcoding_chart.draw(report, "7", "abc1234", "v0.9.2")
            legend = max(float(y) for y in re.findall(r'class="legend" x="[0-9.]+" y="([0-9.]+)"', svg))
            grid = r'y1="([0-9.]+)" x2="[0-9.]+" y2="[0-9.]+" stroke="var\(--grid\)"'
            return min(float(y) for y in re.findall(grid, svg)) - legend

        two_rows = gap()
        with unittest.mock.patch.object(transcoding_chart, "servers", transcoding_chart.servers[:-1]):
            change = transcoding_chart.chart_change.Change(None, machine)
            self.assertEqual(len(transcoding_chart.Layout(report, change, 7).legend_rows), 1)
            one_row = gap()
        self.assertEqual(two_rows, one_row)

    def test_one_round_says_so(self):
        svg = transcoding_chart.draw(read(report_text(rounds=1)), "7", "abc1234", "v0.9.2")
        self.assertIn("64 connections, one round.", svg)

    def test_a_server_with_no_peak_and_no_reason_stops_the_chart(self):
        text = "\n".join(line for line in report_text().split("\n") if not line.startswith("| grpc-gateway"))
        self.assertEqual(transcoding_chart.missing(read(text)), "grpc-gateway get")
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "report.md")
            pathlib.Path(path).write_text(text)
            arguments = ["transcoding_chart.py", path, "1", "abc", "v0.9.2", os.path.join(folder, "out.svg")]
            with unittest.mock.patch.object(sys, "argv", arguments), self.assertRaises(SystemExit) as stop:
                transcoding_chart.main()
        self.assertIn("grpc-gateway get", str(stop.exception))


if __name__ == "__main__":
    unittest.main()
