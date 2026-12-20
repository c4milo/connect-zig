"""Tests of tools/fullstack_chart_latency.py: the rate the right panel of tools/fullstack_chart.py
draws, its axis of time, and each server's row (tools/scripts_test.sh)."""

import pathlib
import re
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import fullstack_chart_latency as latency

Row = latency.Row
# How the panel writes a row's histogram: its start at the row's foot, then a step for each bin.
histogram_pattern = re.compile(r'<path d="M([0-9.]+),([0-9.]+)((?:V[0-9.]+H[0-9.]+)+)V[0-9.]+Z" fill="var\((--\w+)\)"')
step_pattern = re.compile(r"V([0-9.]+)H([0-9.]+)")
line_pattern = re.compile(r'<line x1="([0-9.]+)" y1="[0-9.]+" x2="[0-9.]+" y2="[0-9.]+" stroke="var\(--ink\)"([^/]*)/>')


def row(p50=1.0, p99=10.0, busy=0.5, held=True, first=60, calls=(1,)):
    return Row(p50, p99, busy, held, first, list(calls))


def panel_of(rows, limit_ms=100):
    """A panel of the servers of `rows`, each a server's rows by their rate, with 20 bins a decade."""
    return latency.panel_of(rows, list(rows), 20, limit_ms)


def drawn(panel, left=100, right=400, rows_top=50):
    parts = []
    looks = {server: ("--zig", None) for server in panel.rows}
    latency.draw(parts.append, panel, looks, (left, right, rows_top))
    return "\n".join(parts)


class ReadTest(unittest.TestCase):
    def test_the_report_states_the_bins_of_a_decade(self):
        self.assertEqual(latency.bins_of("to 10^((b+1)/20) µs, so a decade of time holds 20 bins."), 20)
        self.assertIsNone(latency.bins_of("| connect-zig | 35,600 | 0.50 | 2.00 |"))

    def test_a_row_of_the_table_gives_its_rate_and_its_step(self):
        cells = {
            "server": "connect-zig",
            "spans/s sent": "1,139,200",
            "p50 ms": "0.52",
            "p99 ms": "41.30",
            "core busy": "87%",
            "the step": "held",
            "first bin": "48",
            "calls in each bin": "3 0 12",
        }
        self.assertEqual(latency.row_of(cells), (1_139_200, Row(0.52, 41.3, 0.87, True, 48, [3, 0, 12])))
        cells.update({"the step": "p99 past 100 ms", "calls in each bin": "—"})
        self.assertEqual(latency.row_of(cells)[1], Row(0.52, 41.3, 0.87, False, 48, []))


class RateTest(unittest.TestCase):
    def test_the_rate_is_the_highest_that_every_server_held(self):
        rows = {
            "fast": {100: row(), 200: row(), 300: row(), 400: row(held=False)},
            "slow": {100: row(), 200: row(), 300: row(held=False)},
        }
        self.assertEqual(latency.common_rate(rows, ["fast", "slow"]), (200, True))
        # A chart of the fast server alone draws its own highest rate.
        self.assertEqual(latency.common_rate(rows, ["fast"]), (300, True))

    def test_with_no_rate_that_all_held_it_is_the_lowest_each_was_offered(self):
        rows = {"fast": {50: row(), 100: row(), 200: row()}, "slow": {100: row(held=False), 200: row(held=False)}}
        self.assertEqual(latency.common_rate(rows, ["fast", "slow"]), (100, False))

    def test_no_rate_that_each_was_offered_gives_none(self):
        rows = {"fast": {100: row()}, "slow": {50: row(held=False)}}
        self.assertEqual(latency.common_rate(rows, ["fast", "slow"]), (None, False))
        # A server with no row was offered no rate.
        self.assertEqual(latency.common_rate(rows, ["fast", "absent"]), (None, False))

    def test_the_panel_holds_each_server_row_at_the_rate(self):
        rows = {
            "fast": {100: row(p50=1), 200: row(p50=2), 300: row(p50=3)},
            "slow": {100: row(p50=4), 200: row(p50=5), 300: row(held=False)},
        }
        panel = panel_of(rows)
        self.assertEqual((panel.rate, panel.held, panel.bins, panel.limit_ms), (200, True, 20, 100))
        self.assertEqual({server: each.p50 for server, each in panel.rows.items()}, {"fast": 2, "slow": 5})


class ScaleTest(unittest.TestCase):
    def test_the_axis_holds_the_limit_and_the_decade_under_it(self):
        # Bins 84 to 87, 15.8 ms to 25.1 ms, lie inside the decade under the limit of 100 ms.
        panel = panel_of({"only": {1: row(first=84, calls=[1, 2, 3, 1])}})
        self.assertEqual(latency.time_scale(panel), (4, 5, 5))

    def test_the_axis_runs_from_the_first_bin_drawn_to_the_last(self):
        # Bins 46 to 49 start at 10^2.3 µs, and bins 110 to 111 end at 10^5.6 µs.
        rows = {"quick": {1: row(first=46, calls=[5, 5, 5, 5])}, "late": {1: row(first=110, calls=[1, 1])}}
        self.assertEqual(latency.time_scale(panel_of(rows)), (2.3, 5.6, 5))
        # A row with no call moves no end of the axis.
        rows["none"] = {1: row(first=0, calls=[])}
        self.assertEqual(latency.time_scale(panel_of(rows)), (2.3, 5.6, 5))

    def test_a_time_reads_in_its_own_unit(self):
        times = [0.0, 0.52, 0.999, 1.0, 26.58, 999.0, 1000.0, 3832.0]
        self.assertEqual(
            [latency.call_time(time) for time in times],
            ["0 µs", "520 µs", "999 µs", "1 ms", "26.6 ms", "999 ms", "1 s", "3.83 s"],
        )
        self.assertEqual(
            [latency.decade_label(decade) for decade in range(8)],
            ["1 µs", "10 µs", "100 µs", "1 ms", "10 ms", "100 ms", "1 s", "10 s"],
        )


class HistogramTest(unittest.TestCase):
    def steps(self, calls, most, first=60):
        path = latency.histogram_steps(row(first=first, calls=calls), lambda decade: decade * 100, 200, most, 20)
        return path.split("V")[0], [(float(y), float(x)) for y, x in step_pattern.findall(path)]

    def test_a_bin_is_as_high_as_its_share_of_the_row_over_the_highest_of_the_panel(self):
        start, steps = self.steps([10, 30, 60], 0.6)
        # Bin 60 starts at decade 3, and each bin is 1/20 of a decade wide.
        self.assertEqual(start, "M300.0,200")
        self.assertEqual([x for _, x in steps], [305.0, 310.0, 315.0])
        # The bin of 60% fills the histogram's height, 34, and the bin of 30% half of it.
        self.assertEqual([round(200 - y, 1) for y, _ in steps], [5.7, 17.0, 34.0])

    def test_a_bin_that_holds_a_call_is_seen_and_an_empty_one_is_not(self):
        _, steps = self.steps([9997, 0, 1, 2], 1.0)
        # One call of 10,000 would draw 0.003 of a pixel.
        self.assertEqual([round(200 - y, 1) for y, _ in steps], [34.0, 0.0, 1.5, 1.5])


class DrawTest(unittest.TestCase):
    def test_the_highest_bin_of_the_panel_fills_a_row_and_no_other(self):
        rows = {"narrow": {1: row(first=60, calls=[10, 80, 10])}, "wide": {1: row(first=62, calls=[25, 25, 25, 25])}}
        heights = []
        for _, foot, steps, _ in histogram_pattern.findall(drawn(panel_of(rows))):
            heights.append(max(float(foot) - float(y) for y, _ in step_pattern.findall(steps)))
        # The narrow row's bin of 80% fills the height, 34, so the wide row's bins of 25% take 25/80 of it.
        self.assertEqual([round(height, 1) for height in heights], [34.0, 10.6])

    def test_each_row_stands_one_row_height_under_the_one_before(self):
        rows = {name: {1: row()} for name in ("first", "second", "third")}
        feet = [float(foot) for _, foot, _, _ in histogram_pattern.findall(drawn(panel_of(rows), rows_top=50))]
        self.assertEqual(feet, [102.0, 164.0, 226.0])
        self.assertEqual(feet, [latency.base_of(50, index) for index in range(3)])

    def test_a_line_stands_at_the_p50_and_a_dotted_one_at_the_p99(self):
        # The axis runs from 10 ms to 100 ms over 300 pixels from 100: the bins lie in that decade.
        svg = drawn(panel_of({"only": {1: row(p50=10.0, p99=100.0, first=80, calls=[1])}}))
        lines = line_pattern.findall(svg)
        self.assertEqual([(float(x), "dasharray" in rest) for x, rest in lines], [(100.0, False), (400.0, True)])
        svg = drawn(panel_of({"only": {1: row(p50=31.6227766, p99=50.0, first=80, calls=[1])}}))
        self.assertEqual([round(float(x)) for x, _ in line_pattern.findall(svg)], [250, 310])

    def test_the_words_over_a_row_give_its_p50_its_p99_and_its_core(self):
        svg = drawn(panel_of({"only": {1: row(p50=0.52, p99=41.3, busy=0.874)}}))
        self.assertIn('<tspan class="tick">p50 </tspan>520 µs<tspan class="tick"> · p99 </tspan>41.3 ms</text>', svg)
        self.assertIn(">core 87%</text>", svg)

    def test_the_panel_names_its_rate_and_whether_every_server_held_it(self):
        rows = {"fast": {71200: row(), 142400: row()}, "slow": {71200: row(), 142400: row(held=False)}}
        svg = drawn(panel_of(rows))
        self.assertIn(">Latency at 71,200 spans a second</text>", svg)
        self.assertIn(">the highest rate that every server held</text>", svg)
        rows["slow"][71200] = row(held=False)
        svg = drawn(panel_of(rows))
        self.assertIn(">Latency at 71,200 spans a second</text>", svg)
        self.assertIn(">the lowest rate, not sustained by all</text>", svg)
        self.assertIn("a rate that not every server held", latency.description(panel_of(rows)))

    def test_a_server_with_no_step_or_no_call_says_so(self):
        rows = {"fast": {1: row(), 2: row()}, "none": {1: row(first=0, calls=[])}}
        svg = drawn(panel_of(rows))
        self.assertIn(">no call answered</text>", svg)
        self.assertEqual(len(histogram_pattern.findall(svg)), 1)
        panel = panel_of(rows)
        panel.rows["none"] = None
        self.assertIn(">no step at this rate</text>", drawn(panel))
        # No rate that each server was offered: the panel draws no row.
        svg = drawn(panel_of({"fast": {1: row()}, "slow": {2: row()}}))
        self.assertIn(">no rate that each server was offered</text>", svg)
        self.assertEqual(histogram_pattern.findall(svg), [])

    def test_the_axis_names_each_decade_and_marks_the_limit(self):
        svg = drawn(panel_of({"only": {1: row(first=42, calls=[1] * 60)}}))
        ticks = re.findall(r'<text class="tick" x="[0-9.]+" y="[0-9.]+" text-anchor="middle">([^<]+)</text>', svg)
        self.assertEqual(ticks, ["1 ms", "10 ms", "100 ms"])
        # The dashed line of the limit, 100 ms, at 2.9 of the axis's 3 decades.
        self.assertIn(
            '<path d="M390.0,68V102" fill="none" stroke="var(--ink2)" stroke-width="1" stroke-dasharray="4 3"/>', svg
        )
        # A decade narrower than its label names every second decade.
        svg = drawn(panel_of({"only": {1: row(first=0, calls=[1] * 180)}}))
        ticks = re.findall(r'<text class="tick" x="[0-9.]+" y="[0-9.]+" text-anchor="middle">([^<]+)</text>', svg)
        self.assertEqual(ticks, ["1 µs", "100 µs", "10 ms", "1 s", "100 s"])

    def test_a_light_fill_takes_its_outline(self):
        panel = panel_of({"only": {1: row()}})
        parts = []
        latency.draw(parts.append, panel, {"only": ("--zigv", "--zig")}, (100, 400, 50))
        self.assertIn('fill="var(--zigv)" stroke="var(--zig)" stroke-width="1"/>', "\n".join(parts))

    def test_the_legend_names_each_mark(self):
        parts = []
        latency.draw_legend(parts.append, 24, 200, 100)
        words = re.findall(r">([^<]+)</text>", "\n".join(parts))
        self.assertEqual(words, ["p50", "p99", "100 ms limit on p99"])


if __name__ == "__main__":
    unittest.main()
