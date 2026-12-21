"""Tests of tools/websocket_rounds.py (tools/scripts_test.sh): its reading of the WebSocket
benchmark's rounds, and the verdict of each value against the previous tag's build."""

import contextlib
import io
import pathlib
import sys
import tempfile
import unittest
import unittest.mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import chart_text
import websocket_rounds

header = "| round | build | message | messages/s | rate /s | p50 µs | p99 µs | p99.9 µs |"


def row(round_number, build, message, rate, p50=80, p99=640):
    """A row of the table. Round 0 holds no latency."""
    if round_number == 0:
        return f"| 0 | {build} | {message} | {rate} | – | – | – | – |"
    return f"| {round_number} | {build} | {message} | {rate} | 100000 | {p50} | {p99} | 1900 |"


def log_text(change_rates=(430000, 436000, 429000), change_p99=(700, 610, 690)):
    """A log of three rounds after round 0: the change's small rate and p99 as given, each other
    value the same in both builds."""
    lines = ["Machine: Neoverse-N2, aarch64", "Base: v0.13.0, commit fb4a774; change: commit 1234abc", header]
    lines += ["| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |"]
    lines += [row(0, build, message, 1) for build in websocket_rounds.builds for message in websocket_rounds.messages]
    for index, base_rate in enumerate((401000, 398000, 404000)):
        lines.append(row(index + 1, "base", "small", base_rate))
        lines.append(row(index + 1, "change", "small", change_rates[index], p99=change_p99[index]))
        for build in websocket_rounds.builds:
            lines.append(row(index + 1, build, "medium", 150000))
    return "\n".join(lines)


def read(text):
    with tempfile.NamedTemporaryFile("w", suffix=".log") as file:
        file.write(text + "\n")
        file.flush()
        return websocket_rounds.read(file.name)


class RoundsTest(unittest.TestCase):
    def test_reads_each_round_after_round_0(self):
        machine, base, rows = read(log_text())
        self.assertEqual((machine, base), ("Neoverse-N2, aarch64", "v0.13.0"))
        self.assertEqual([r["messages/s"] for r in rows[("base", "small")]], [401000, 398000, 404000])
        self.assertEqual(rows[("change", "medium")][0]["p99 µs"], 640)
        self.assertIsNone(websocket_rounds.missing(rows))

    def test_reads_a_log_that_github_wrote(self):
        self.assertEqual(read(chart_text.github_log(log_text())), read(log_text()))

    def test_a_change_counts_when_it_moved_and_each_round_lies_apart(self):
        found = websocket_rounds.comparison(read(log_text())[2])
        text = websocket_rounds.summary("v0.13.0", found)
        self.assertIn("| small, messages a second, closed loop | 401,000 | 430,000 | ▲ 7% better |", text)
        self.assertIn("| medium, messages a second, closed loop | 150,000 | 150,000 | ≈ +0.0% |", text)

    def test_a_change_whose_rounds_overlap_counts_nothing(self):
        found = websocket_rounds.comparison(read(log_text(change_p99=(700, 600, 690)))[2])
        self.assertIn(
            "| small, p99 µs, open loop | 640 | 690 | ≈ -7.8%, rounds overlap |",
            websocket_rounds.summary("v0.13.0", found),
        )

    def test_a_worse_latency_is_worse(self):
        found = websocket_rounds.comparison(read(log_text(change_p99=(700, 710, 690)))[2])
        self.assertIn(
            "| small, p99 µs, open loop | 640 | 700 | ▼ 9% worse |", websocket_rounds.summary("v0.13.0", found)
        )

    def test_a_missing_build_stops_the_summary(self):
        text = "\n".join(line for line in log_text().split("\n") if "| change | medium |" not in line)
        with tempfile.NamedTemporaryFile("w", suffix=".log") as file:
            file.write(text + "\n")
            file.flush()
            with (
                unittest.mock.patch.object(sys, "argv", ["websocket_rounds.py", file.name]),
                contextlib.redirect_stdout(io.StringIO()),
                self.assertRaises(SystemExit) as stop,
            ):
                websocket_rounds.main()
        self.assertEqual(stop.exception.code, f"{file.name}: no round of change medium")


if __name__ == "__main__":
    unittest.main()
