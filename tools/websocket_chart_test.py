"""Tests of tools/websocket_chart.py (tools/scripts_test.sh): each chart of the WebSocket benchmark,
its marks against the previous tag's build in the same job, and its file of values."""

import contextlib
import io
import json
import pathlib
import sys
import tempfile
import unittest
import unittest.mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import chart_text
import websocket_chart
import websocket_rounds_test

log = (
    websocket_rounds_test.log_text()
    + "\nMessages: small 64 octets, medium 1024 octets of text, protobuf binary codec"
    + "\nRates: small 100000/s, medium 100000/s in the open loop, 5% of the lower peak of round 0"
)


class WebSocketChartTest(unittest.TestCase):
    def test_the_throughput_chart_marks_a_change_whose_rounds_lie_apart(self):
        svg = chart_text.drawn(websocket_chart, log, "7", "1234abc", "v0.13.0+3", "throughput")
        self.assertEqual(
            chart_text.title_of(svg), "connect-zig echoes 430,000 small messages a second over WebSocket, on arm64"
        )
        self.assertIn("430,000/s, v0.13.0 401,000/s", svg)
        self.assertIn("▲7%", svg)
        self.assertIn("small messages of 64 octets, medium messages of 1,024 octets", svg)
        self.assertIn("v0.13.0 ran in turns with this build in the same job.", svg)

    def test_the_latency_chart_names_each_rate_and_marks_nothing_within_the_spread(self):
        svg = chart_text.drawn(websocket_chart, log, "7", "1234abc", "v0.13.0+3", "latency")
        self.assertIn("in 80 µs at the p50", chart_text.title_of(svg))
        self.assertIn("An open loop at 5% of the lower peak of round 0 (small 100,000/s, medium 100,000/s)", svg)
        self.assertIn("690 µs, v0.13.0 640 µs</text>", svg)
        self.assertNotIn('class="worse"', svg)

    def test_a_log_with_no_line_of_rates_names_a_fixed_rate(self):
        bare = websocket_rounds_test.log_text()
        svg = chart_text.drawn(websocket_chart, bare, "7", "1234abc", "v0.13.0+3", "latency")
        self.assertIn("An open loop at a fixed rate (small 100,000/s", svg)

    def test_no_text_passes_an_edge_or_crosses_another(self):
        for kind in websocket_chart.kinds:
            svg = chart_text.drawn(websocket_chart, log, "7", "1234abc", "v0.13.0+3", kind)
            self.assertEqual(chart_text.faults(svg), [], kind)
            self.assertEqual(chart_text.over_bars(svg), [], kind)

    def test_the_file_of_values_holds_each_base_and_its_rounds(self):
        with tempfile.TemporaryDirectory() as folder:
            path = pathlib.Path(folder, "log.md")
            path.write_text(log + "\n")
            out = pathlib.Path(folder, "websocket-throughput.svg")
            command = ["websocket_chart.py", str(path), "7", "1234abc", "v0.13.0+3", "throughput", str(out)]
            with unittest.mock.patch.object(sys, "argv", command), contextlib.redirect_stdout(io.StringIO()):
                websocket_chart.main()
            values = json.loads(out.with_suffix(".json").read_text())
        record = values["values"]["small throughput"]
        self.assertEqual(values["chart"], "websocket-throughput")
        self.assertEqual(record["value"], 430000)
        self.assertEqual(record["base"]["label"], "v0.13.0")
        self.assertEqual(record["base"]["rounds"], [401000, 398000, 404000])
        self.assertEqual(record["base"]["value_rounds"], [430000, 436000, 429000])

    def test_an_unknown_kind_stops_the_chart(self):
        with self.assertRaises(SystemExit) as stop:
            chart_text.drawn(websocket_chart, log, "7", "1234abc", "v0.13.0+3", "speed")
        self.assertEqual(stop.exception.code, "websocket_chart.py: the kind is throughput or latency, not 'speed'")


if __name__ == "__main__":
    unittest.main()
