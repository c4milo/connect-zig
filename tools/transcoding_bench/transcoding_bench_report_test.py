"""Tests of tools/transcoding_bench/transcoding_bench_report.py: the medians, the rates held, and the tables
(tools/scripts_test.sh)."""

import os
import pathlib
import sys
import tempfile
import unittest
import unittest.mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import transcoding_bench_report

ticks = 100


def peak_line(round_number, server, call, rate, upstream=-1, cpu=1000, halves=None, split=None):
    """A peak of 10 s: p50 1 ms, p99 3 ms, `cpu` ticks of the server's CPU, 64 MiB, and as many
    calls in each half of the round unless `halves` gives them. `split` gives the user and the
    system ticks, which an older line does not hold."""
    first, second = halves or (rate * 5, rate * 5)
    line = f"peak {round_number} {server} {call} {rate} {rate * 10} 1000 3000 {cpu} {upstream} 65536 {first} {second}"
    return line + (f" {split[0]} {split[1]}" if split else "") + "\n"


def report_of(path):
    """The report of the results at `path`, of rounds of 10 s."""
    with unittest.mock.patch.object(transcoding_bench_report.machine, "machine", return_value="a machine"):
        return transcoding_bench_report.report(
            path, ticks, ["h2load 1", "oha 1", "servers", "a placement", "3", "64", "10", "5"]
        )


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
        peaks, _ = transcoding_bench_report.read(self.path)
        self.assertEqual(transcoding_bench_report.median_peak(peaks)["round"], 3)

    def test_an_even_count_takes_the_lower_middle(self):
        self.write(peak_line(1, "envoy", "get", 900), peak_line(2, "envoy", "get", 1200))
        peaks, _ = transcoding_bench_report.read(self.path)
        self.assertEqual(transcoding_bench_report.median_peak(peaks)["rate"], 900)

    def steps(self, *pairs):
        self.write(*(step_line(1, "aspnet", "get", rate, verdict) for rate, verdict in pairs))
        return transcoding_bench_report.read(self.path)[1]

    def test_a_step_held_below_a_failure_is_exact(self):
        best, mark = transcoding_bench_report.held(self.steps((500, "pass"), (700, "latency"), (600, "pass")))
        self.assertEqual((best["rate"], mark), (600, ""))

    def test_a_step_held_below_a_load_failure_is_a_floor(self):
        best, mark = transcoding_bench_report.held(self.steps((500, "pass"), (600, "load")))
        self.assertEqual((best["rate"], mark), (500, "≥ "))

    def test_the_lowest_failure_above_decides_the_mark(self):
        best, mark = transcoding_bench_report.held(self.steps((500, "pass"), (700, "load"), (600, "latency")))
        self.assertEqual((best["rate"], mark), (500, ""))

    def test_a_climb_with_no_failure_is_a_floor(self):
        best, mark = transcoding_bench_report.held(self.steps((500, "pass"), (600, "pass")))
        self.assertEqual((best["rate"], mark), (600, "≥ "))

    def test_a_climb_with_no_pass_holds_nothing(self):
        self.assertEqual(transcoding_bench_report.held(self.steps((500, "short"))), (None, ""))

    def test_the_report_gives_a_ratio_and_a_row_for_each_server(self):
        self.write(
            peak_line(1, "connect-zig", "get", 3000),
            peak_line(1, "envoy", "get", 1000, upstream=300),
            step_line(1, "connect-zig", "get", 2400, "pass"),
            step_line(1, "connect-zig", "get", 2700, "latency"),
            step_line(1, "envoy", "get", 500, "latency"),
        )
        text = report_of(self.path)
        self.assertIn("| Call | Next fastest | envoy |", text)
        self.assertIn("| get | envoy, 3.00x | 3.00x |", text)
        # 10 s of CPU over 30,000 calls, and 3 s of the upstream's over 10,000.
        self.assertIn("| connect-zig | 3,000 | 1.00 / 3.00 ms | 333.3 µs | 2,400, p99 2.5 ms | 64.0 MiB |", text)
        self.assertIn(
            "| envoy | 1,000 | 1.00 / 3.00 ms | 1000.0 µs, and 300.0 µs on the upstream "
            "| none: 500 a second ended as latency |",
            text,
        )
        self.assertIn("### Checks of the method\n\nNo result breaks a rule of the method.", text)

    def test_cpu_a_call_gives_the_user_and_the_system_time(self):
        # 2.5 s of user time and 7.5 s of system time over 30,000 calls (design §8 step 64).
        self.write(peak_line(1, "connect-zig", "get", 3000, split=(250, 750)))
        text = report_of(self.path)
        self.assertIn("| connect-zig | 3,000 | 1.00 / 3.00 ms | 333.3 µs (83.3 user, 250.0 system) |", text)
        self.assertIn("- CPU a call gives the server's CPU time over the calls of its peak, then its user", text)

    def test_the_split_comes_before_the_upstream(self):
        self.write(peak_line(1, "envoy", "get", 1000, upstream=300, split=(400, 600)))
        self.assertIn(
            "| envoy | 1,000 | 1.00 / 3.00 ms | 1000.0 µs (400.0 user, 600.0 system), and 300.0 µs on the upstream |",
            report_of(self.path),
        )

    def test_a_cell_gives_each_round_when_the_rounds_differ(self):
        self.write(
            *(peak_line(number, "connect-zig", "get", rate) for number, rate in ((1, 1200), (2, 900), (3, 1000)))
        )
        self.assertIn("| connect-zig | 1,000 (900 / 1,000 / 1,200) |", report_of(self.path))

    def test_a_ratio_is_the_median_of_the_ratios_of_the_rounds(self):
        # Over the fastest other server of each round, the ratios are 2.0, 2.0, and 3.64. The
        # medians' ratio, 3,000 over 1,100, would be 2.73. Over vanguard-go alone they are 2.0,
        # 4.0, and 3.64.
        rounds = {1: (3000, 1000, 1500), 2: (2000, 1000, 500), 3: (4000, 1000, 1100)}
        self.write(
            *(
                peak_line(number, server, "get", rate)
                for number, rates in rounds.items()
                for server, rate in zip(("connect-zig", "envoy", "vanguard-go"), rates, strict=True)
            )
        )
        text = report_of(self.path)
        self.assertIn("| Call | Next fastest | envoy | vanguard-go |", text)
        self.assertIn(
            "| get | vanguard-go, 2.00x (2.00x to 3.64x) | 3.00x (2.00x to 4.00x) | 3.64x (2.00x to 4.00x) |", text
        )

    def test_a_result_that_breaks_a_rule_is_listed(self):
        self.write(
            peak_line(1, "envoy", "get", 1000, cpu=600),
            peak_line(1, "aspnet", "get", 1000, halves=(4000, 6000)),
            peak_line(1, "connect-zig", "get", 3000),
        )
        text = report_of(self.path)
        self.assertIn("- envoy get: round 1: its core ran 60% of the peak, so something else set the peak.", text)
        self.assertIn(
            "- aspnet get: round 1: its calls changed by 33% between the halves of the peak, "
            "so it was not in its steady state.",
            text,
        )

    def test_a_rate_held_above_its_peak_breaks_no_rule_and_the_report_says_why(self):
        # oha's bursts cost a server less a call than h2load's closed loop (design §8 step 57).
        self.write(
            peak_line(1, "vanguard-go", "get", 1000),
            step_line(1, "vanguard-go", "get", 1300, "pass"),
            step_line(1, "vanguard-go", "get", 1500, "latency"),
        )
        text = report_of(self.path)
        self.assertIn("| vanguard-go | 1,000 | 1.00 / 3.00 ms | 1000.0 µs | 1,300, p99 2.5 ms |", text)
        self.assertIn("### Checks of the method\n\nNo result breaks a rule of the method.", text)
        self.assertIn("- A rate held can pass the peak: oha sends its calls in a burst each millisecond", text)

    def test_a_climb_with_no_pass_names_its_lowest_step(self):
        text = transcoding_bench_report.held_text(self.steps((700, "short"), (500, "latency")))
        self.assertEqual(text, "none: 500 a second ended as latency")

    def test_a_server_with_no_climb_says_so(self):
        self.assertEqual(transcoding_bench_report.held_text([]), "no step")

    def test_a_call_that_a_server_does_not_serve_gives_its_reason(self):
        self.write(
            peak_line(1, "connect-zig", "list", 3000),
            peak_line(1, "envoy", "get", 1000),
            "skip envoy list Envoy takes no such rule\n",
        )
        text = report_of(self.path)
        self.assertIn("| list | none | not served |", text)
        self.assertIn("| get | none | none |", text)
        self.assertIn("| envoy | not served: Envoy takes no such rule | | | | |", text)

    def test_the_peak_command_prints_the_median(self):
        self.write(peak_line(1, "envoy", "get", 900), peak_line(1, "envoy", "list", 100))
        peaks, _ = transcoding_bench_report.read(self.path)
        self.assertEqual(
            transcoding_bench_report.median_peak(transcoding_bench_report.of(peaks, "envoy", "list"))["rate"], 100
        )


if __name__ == "__main__":
    unittest.main()
