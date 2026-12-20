"""Tests of tools/fullstack_chart.py: its reading of a production report, the whiskers of its bars,
and the rows its two panels share (tools/scripts_test.sh). tools/fullstack_chart_latency_test.py
holds the tests of the right panel's own parts."""

import itertools
import pathlib
import re
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import chart_change
import chart_text
import fullstack_chart
import fullstack_chart_latency
import fullstack_chart_text

# The marks a label of the chart can carry.
marks = ("≥", "≤", "?")

held_header = (
    "| server | spans/s held | range | resolution | calls/s | p50 ms | p99 ms | core busy | load busy | CPU µs a span "
    "| peak MiB | p99 ≤ 10 ms | the next step |"
)
calls_header = "| server | spans/s sent | p50 ms | p99 ms | core busy | the step | first bin | calls in each bin |"
log_lines = [
    "2026-11-23T10:00:00.1234Z ## Full stack, production over TLS: one gateway core for 33,000 servers",
    "",
    held_header,
    "|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|",
    "| connect-zig | 1,000,000 | 900,000–1,100,000 | +2.5% | 1 | 1 | 40.5 | 90% | 10% | 1 | 1 | 1 | p99 past 100 ms |",
    "| Collector | 100,000 | 90,000–110,000 |  | 1 | 1 | 20 | 90% | 10% | 1 | 1 | 1 | none: the last step passed |",
    "| Vector | none | | | | | | | | | | | a call refused |",
    "",
    "| server | spans/s sent | spans/s taken | p99 ms | core busy | the step |",
    "| connect-zig | 5 | 5 | 1 | 1% | held |",
    "",
    "| exports a connection a second | spans/s sent | connect-zig p99 | connect-zig core | Collector p99 | Collector core |",
    "|--:|--:|--:|--:|--:|--:|",
    "| 1 | 35,600 | 2.00 | 10% | 5.00 | 50% |",
    "| 2 | 71,200 | 3.00 | 20% | 150.00 (p99) | 99% |",
    "| 4 | 142,400 | 200.00 (refused) | 40% |  |  |",
    "",
    "The first round's calls by their time, one row for each step of a server's climb up to its first that failed. A",
    "call's time counts from the instant its schedule set. Bin b holds the calls that took from 10^(b/20) µs up",
    "to 10^((b+1)/20) µs, so a decade of time holds 20 bins.",
    "",
    calls_header,
    "|---|--:|--:|--:|--:|---|--:|---|",
    "| connect-zig | 35,600 | 0.50 | 2.00 | 10% | held | 50 | 1 5 20 9 3 0 1 |",
    "| connect-zig | 71,200 | 0.60 | 3.00 | 20% | held | 52 | 4 30 12 2 |",
    "| connect-zig | 142,400 | 90.00 | 200.00 | 40% | a call refused | 90 | 3 8 20 |",
    "| Collector | 35,600 | 1.50 | 5.00 | 50% | held | 58 | 2 9 30 8 1 |",
    "| Collector | 71,200 | 40.00 | 150.00 | 99% | p99 past 100 ms | 90 | 5 10 40 9 0 0 0 0 0 0 0 0 0 1 |",
    "| Vector | 35,600 | 0.00 | 0.00 | 3% | a call refused | 0 | — |",
    "Machine: x86_64, AMD EPYC 7763, 4 CPUs, Linux 6.8.",
    "## Full stack, production over cleartext h2: one gateway core for 33,000 servers",
    held_header,
    "| connect-zig | 7 | 7–7 | +1.0% | 1 | 1 | 1 | 1% | 1% | 1 | 1 | 1 | p99 past 100 ms |",
]
log = "\n".join(log_lines)
# The TLS table of every Connect receiver beside its twin that validates each export.
validate_names = [
    ("connect-zig", "800,000"),
    ("connect-zig + protovalidate", "700,000"),
    ("connect-go", "100,000"),
    ("connect-go + protovalidate-go", "60,000"),
    ("connect-rust", "300,000"),
    ("connect-rust + protovalidate-buffa", "280,000"),
]
# Each receiver's step at 35,600 spans a second, in the order of `validate_names`: its p50 and its
# p99 in milliseconds, its core's share, its first bin, and the calls of each bin. Each differs, so
# a chart that draws one server's row for another shows.
validate_steps = [
    ("0.30", "0.38", "10%", 47, "4 30 60 12 2 1"),
    ("0.40", "0.53", "12%", 50, "3 25 60 20 4 1"),
    ("0.90", "1.33", "45%", 56, "2 10 40 60 18 6 2"),
    ("1.20", "1.68", "61%", 59, "5 30 60 25 9 3"),
    ("0.50", "0.60", "20%", 51, "6 40 60 15 3 0 1"),
    ("0.60", "0.75", "23%", 53, "2 20 60 30 5 1"),
]


def validate_log_text():
    """The TLS table of every Connect receiver beside its twin that validates, with each step."""
    return "\n".join(
        [
            "## Full stack, production over TLS: one gateway core for 33,000 servers",
            held_header,
            "|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|",
            *(
                f"| {name} | {spans} | {spans}–{spans} | +2.5% | 1 | 1 | 40.5 | 90% | 10% | 1 | 1 | 1 | p99 past 100 ms |"
                for name, spans in validate_names
            ),
            "",
            "| exports a connection a second | spans/s sent | "
            + " | ".join(f"{name} p99 | {name} core" for name, _ in validate_names)
            + " |",
            "|--:|--:|" + "--:|--:|" * len(validate_names),
            "| 1 | 35,600 | " + " | ".join(f"{p99} | {core}" for _, p99, core, _, _ in validate_steps) + " |",
            "| 2 | 71,200 | " + " | ".join("150.00 (p99) | 99%" for _ in validate_names) + " |",
            "",
            "to 10^((b+1)/20) µs, so a decade of time holds 20 bins.",
            calls_header,
            *(
                f"| {name} | 35,600 | {p50} | {p99} | {core} | held | {first} | {counts} |"
                for (name, _), (p50, p99, core, first, counts) in zip(validate_names, validate_steps, strict=True)
            ),
            *(
                f"| {name} | 71,200 | 30.00 | 150.00 | 99% | p99 past 100 ms | 70 | 2 9 30 60 20 |"
                for name, _ in validate_names
            ),
            "Machine: aarch64, Neoverse-N2, 4 CPUs, Linux 6.8.",
        ]
    )


validate_log = validate_log_text()


def read(text, over="over TLS", validate=False):
    with tempfile.NamedTemporaryFile("w", suffix=".log") as file:
        file.write(text + "\n")
        file.flush()
        return fullstack_chart.read(file.name, over, fullstack_chart.looks_of(validate))


class ReadTest(unittest.TestCase):
    def test_reads_the_table_of_the_transport_alone(self):
        held, _, machine = read(log)
        self.assertEqual(sorted(held), ["Collector", "connect-zig"])
        self.assertEqual(
            held["connect-zig"],
            {"spans": 1_000_000, "p99": 40.5, "gap": 0.025, "floor": False, "low": 900_000, "high": 1_100_000},
        )
        # A climb whose every step passed gives no resolution: its rate is a floor.
        self.assertEqual((held["Collector"]["gap"], held["Collector"]["floor"]), (None, True))
        self.assertEqual(machine, "x86_64, AMD EPYC 7763")

    def test_reads_the_calls_of_each_step_by_their_time(self):
        _, calls, _ = read(log)
        row = fullstack_chart_latency.Row
        self.assertEqual(calls.bins, 20)
        self.assertEqual(sorted(calls.rows), ["Collector", "Vector", "connect-zig"])
        self.assertEqual(
            calls.rows["connect-zig"],
            {
                35600: row(0.5, 2.0, 0.1, True, 50, [1, 5, 20, 9, 3, 0, 1]),
                71200: row(0.6, 3.0, 0.2, True, 52, [4, 30, 12, 2]),
                142400: row(90.0, 200.0, 0.4, False, 90, [3, 8, 20]),
            },
        )
        # A step with no call answered holds no bin.
        self.assertEqual(calls.rows["Vector"], {35600: row(0.0, 0.0, 0.03, False, 0, [])})

    def test_a_table_of_another_kind_ends_the_table_before_it(self):
        # The long step's table follows the table of the rates held, and its rows start with a
        # server's name too: none of them is a rate held.
        held, _, _ = read(log)
        self.assertEqual(held["connect-zig"]["spans"], 1_000_000)
        # A row of a server the chart does not draw leaves the table open for the rows after it.
        other = "| connect-go + protovalidate-go | 5 | 5–5 | | 1 | 1 | 1 | 1% | 1% | 1 | 1 | 1 | a call refused |"
        text = log.replace("| Collector | 100,000 |", f"{other}\n| Collector | 100,000 |")
        self.assertEqual(sorted(read(text)[0]), ["Collector", "connect-zig"])

    def test_reads_the_cleartext_table_for_cleartext(self):
        held, _, _ = read(log, "over cleartext h2")
        self.assertEqual(list(held), ["connect-zig"])
        self.assertEqual(held["connect-zig"]["spans"], 7)


class WhiskerTest(unittest.TestCase):
    def test_a_report_of_rounds_spans_the_range_with_a_cap_at_each_end(self):
        item = {"spans": 1000, "low": 800, "high": 1200, "gap": 0.02}
        # The panel's greatest rate, 2000, is 200 pixels wide from 100.
        start, end, caps = fullstack_chart.whisker(item, 2000, 100, 200, 100)
        self.assertEqual((start, end, caps), (180, 220, (180, 220)))

    def test_a_report_of_one_climb_reaches_the_step_that_failed(self):
        start, end, caps = fullstack_chart.whisker({"spans": 1000, "gap": 0.5}, 2000, 100, 200, 100)
        # The bar ends at 200, and the step that failed lies 50% above its rate.
        self.assertEqual((start, end, caps), (200, 250, (250,)))

    def test_a_floor_has_no_whisker(self):
        self.assertIsNone(fullstack_chart.whisker({"spans": 1000, "gap": None}, 2000, 100, 200, 100))


class TitleTest(unittest.TestCase):
    def test_a_ratio_over_a_floor_is_at_most_its_value(self):
        held, _, _ = read(log)
        self.assertEqual(fullstack_chart_text.bound(held, "connect-zig", "Collector"), ("≤", "at most "))
        self.assertEqual(fullstack_chart_text.bound(held, "Collector", "connect-zig"), ("≥", "at least "))
        self.assertEqual(fullstack_chart_text.bound(held, "connect-zig", "connect-zig"), ("", ""))
        title = fullstack_chart.title_of(held, ["connect-zig", "Collector"], False)
        self.assertEqual(
            title, "One core holds at most 10.0 times the Collector's spans a second, with p99 under 100 ms"
        )

    def test_the_bar_label_gives_connect_zig_over_the_server(self):
        held, _, _ = read(log)
        self.assertEqual(fullstack_chart.bar_ratio(held, "Collector", False), ", connect-zig ≤10.0×")
        self.assertEqual(fullstack_chart.bar_ratio(held, "connect-zig", False), "")


class DrawTest(unittest.TestCase):
    def draw(self, held, calls, machine, transport="tls"):
        return fullstack_chart.draw(
            transport, held, calls, machine, "run 1", "abc1234", "v0.9.2", architecture="x86-64"
        )

    def test_no_text_passes_an_edge_or_crosses_another(self):
        held, calls, machine = read(log)
        self.assertEqual(chart_text.faults(self.draw(held, calls, machine)), [])
        held, calls, machine = read(validate_log, validate=True)
        self.assertEqual(chart_text.faults(self.draw(held, calls, machine, "validate")), [])

    def test_a_bar_and_its_row_of_the_right_panel_share_one_row(self):
        held, calls, machine = read(validate_log, validate=True)
        svg = self.draw(held, calls, machine, "validate")
        # Each bar's path starts at its top, and each histogram's at its foot.
        bars = [float(top) for top in re.findall(r'<path d="M\d+,([0-9.]+) h', svg)]
        feet = [float(foot) for foot in re.findall(r'<path d="M[0-9.]+,([0-9.]+)V[0-9.]+H', svg)]
        self.assertEqual(len(bars), len(validate_names))
        self.assertEqual([foot - fullstack_chart_latency.histogram_height for foot in feet], bars)
        self.assertEqual({round(after - before) for before, after in itertools.pairwise(bars)}, {62})

    def test_each_row_of_the_right_panel_draws_its_own_server_s_step(self):
        held, calls, machine = read(validate_log, validate=True)
        svg = self.draw(held, calls, machine, "validate")
        times = re.findall(r'p50 </tspan>([^<]+)<tspan class="tick"> · p99 </tspan>([^<]+)</text>', svg)
        cores = re.findall(r">core (\d+%)</text>", svg)
        self.assertEqual(
            times,
            [("300 µs", "380 µs"), ("400 µs", "530 µs"), ("900 µs", "1.33 ms")]
            + [("1.2 ms", "1.68 ms"), ("500 µs", "600 µs"), ("600 µs", "750 µs")],
        )
        self.assertEqual(cores, [core for _, _, core, _, _ in validate_steps])
        # Each histogram has the shape of its own server's calls.
        histograms = re.findall(r'<path d="(M[0-9.]+,[0-9.]+V[^"]+)Z" fill=', svg)
        self.assertEqual([path.count("H") for path in histograms], [len(c.split()) for *_, c in validate_steps])
        self.assertEqual(len(set(histograms)), len(validate_steps))

    def test_the_right_panel_draws_the_highest_rate_that_every_server_held(self):
        held, calls, machine = read(log)
        svg = self.draw(held, calls, machine)
        # connect-zig held 71,200 spans a second too, and the Collector did not.
        self.assertIn(">Latency at 35,600 spans a second<", svg)
        self.assertIn(">the highest rate that every server held<", svg)
        self.assertIn("at the highest rate that every server here held.", svg)
        self.assertIn(
            "Latency at 35,600 spans a second, the highest rate that every server held: "
            "connect-zig p50 500 µs and p99 2 ms, Collector p50 1.5 ms and p99 5 ms.",
            svg,
        )
        # With no rate that both held, the lowest rate that each was offered.
        calls.rows["Collector"][35600] = calls.rows["Collector"][35600]._replace(held=False)
        svg = self.draw(held, calls, machine)
        self.assertIn(">Latency at 35,600 spans a second<", svg)
        self.assertIn(">the lowest rate, not sustained by all<", svg)
        self.assertIn("at the lowest rate of the climb.", svg)
        self.assertEqual(chart_text.faults(svg), [])
        # With no rate that each was offered, the panel draws no row, and the subtitle names none.
        del calls.rows["Collector"]
        svg = self.draw(held, calls, machine)
        self.assertIn(">no rate that each server was offered<", svg)
        self.assertNotIn("Each row on the right", svg)
        self.assertEqual(chart_text.faults(svg), [])

    def test_the_subtitle_explains_each_mark_a_label_carries(self):
        # The Collector's climb passed every step: its rate is at least its value, and connect-zig's
        # ratio over it at most its value.
        held, calls, machine = read(log)
        svg = self.draw(held, calls, machine)
        self.assertEqual(chart_text.unexplained_marks(svg, marks), [])
        self.assertEqual(lines_of_marks(svg), ["≥", "≤"])
        # Both climbs passed every step: the ratio of two floors is bounded by neither.
        held["connect-zig"].update(gap=None, floor=True)
        svg = self.draw(held, calls, machine)
        self.assertEqual(chart_text.unexplained_marks(svg, marks), [])
        self.assertEqual(lines_of_marks(svg), ["≥", "?"])
        # No climb passed every step: no label carries a mark, and the subtitle explains none.
        for item in held.values():
            item.update(gap=0.05, floor=False)
        svg = self.draw(held, calls, machine)
        self.assertEqual(chart_text.unexplained_marks(svg, marks), [])
        self.assertEqual(lines_of_marks(svg), [])

    def test_the_title_ends_with_the_architecture_that_the_log_names(self):
        # The machine line as tools/fullstack/machine.py writes it.
        text = log.replace(
            "x86_64, AMD EPYC 7763, 4 CPUs, Linux 6.8.", "AMD EPYC 7763, 4 CPUs, Linux 6.8.0 on aarch64."
        )
        title = chart_text.title_of(chart_text.drawn(fullstack_chart, text, "1", "abc1234", "v0.9.2", "tls"))
        self.assertEqual(
            title, "One core holds at most 10.0 times the Collector's spans a second, with p99 under 100 ms, on arm64"
        )


class MainTest(unittest.TestCase):
    def arguments(self, transport):
        return ("1", "abc1234", "v0.9.2", transport)

    def test_draws_each_transport_from_a_log(self):
        svg = chart_text.drawn(fullstack_chart, log, *self.arguments("tls"))
        self.assertIn(">Latency at 35,600 spans a second<", svg)
        svg = chart_text.drawn(fullstack_chart, validate_log, *self.arguments("validate"))
        self.assertEqual(len(re.findall(r"<path d=\"M[0-9.]+,[0-9.]+V[0-9.]+H", svg)), len(validate_names))

    def test_a_log_whose_steps_kept_no_call_times_draws_no_chart(self):
        # The report of a run before the steps kept their calls' times ends at its first round's table.
        start, end = log_lines.index(calls_header) - 4, log_lines.index(calls_header) + 8
        older = "\n".join(log_lines[:start] + log_lines[end:])
        self.assertEqual(sorted(read(older)[0]), ["Collector", "connect-zig"])
        with self.assertRaises(SystemExit) as exit_of:
            chart_text.drawn(fullstack_chart, older, *self.arguments("tls"))
        self.assertIn("no table of the first round's calls by their time over TLS", str(exit_of.exception))
        # The table with no line that states its bins draws no chart either.
        unstated = log.replace("so a decade of time holds 20 bins.", "")
        with self.assertRaises(SystemExit):
            chart_text.drawn(fullstack_chart, unstated, *self.arguments("tls"))


class ReferenceTest(unittest.TestCase):
    def test_each_connect_zig_bar_names_its_receiver_on_connect_rust(self):
        held, calls, machine = read(validate_log, validate=True)
        change = chart_change.Change(None, machine)
        fullstack_chart.draw("validate", held, calls, machine, "run 1", "abc1234", "v0.9.2", change)
        self.assertEqual(change.records["connect-zig"]["reference"], {"label": "connect-rust", "value": 300000})
        self.assertEqual(
            change.records["connect-zig + protovalidate"]["reference"],
            {"label": "connect-rust + protovalidate-buffa", "value": 280000},
        )

    def test_a_table_with_no_receiver_on_connect_rust_names_no_reference(self):
        held, _, _ = read(validate_log, validate=True)
        del held["connect-rust"]
        self.assertIsNone(fullstack_chart.reference_of(held, "connect-zig"))
        self.assertIsNone(fullstack_chart.reference_of(held, "connect-go"))


def lines_of_marks(svg):
    """The marks the subtitle explains, in its order."""
    lines = [words for words, _, kind in chart_text.texts_of(svg) if kind == "sub"]
    return [mark for line in lines for mark in marks if line.startswith(f"{mark} marks")]


if __name__ == "__main__":
    unittest.main()
